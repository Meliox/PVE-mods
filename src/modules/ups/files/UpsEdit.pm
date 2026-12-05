package PVE::PVEMods::UPS::Edit;

use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Exporter 'import';

our @EXPORT_OK = qw(mask_config restore_config);

my %safe_directives = (
    'nut.conf' => { map { $_ => 1 } qw(MODE) },
    'ups.conf' => { map { $_ => 1 } qw(
        driver port desc vendorid productid vendor product serial bus device
        pollinterval pollfreq maxretry maxstartdelay maxretrydelay
    ) },
    'upsd.conf' => { map { $_ => 1 } qw(
        LISTEN MAXAGE MAXCONN STATEPATH DEBUG_MIN TRACKINGDELAY
    ) },
    'upsd.users' => { map { $_ => 1 } qw(actions instcmds upsmon) },
    'upsmon.conf' => { map { $_ => 1 } qw(
        MINSUPPLIES POLLFREQ POLLFREQALERT HOSTSYNC DEADTIME FINALDELAY
        POWERDOWNFLAG NOTIFYFLAG RBWARNTIME NOCOMMWARNTIME NOPARENT
    ) },
    'upssched.conf' => { map { $_ => 1 } qw(AT PIPEFN LOCKFN) },
);

sub _is_visible {
    my ($file, $line) = @_;
    return 1 if $line =~ /^\s*$/;
    return 1 if ($file eq 'ups.conf' || $file eq 'upsd.users')
        && $line =~ /^\s*\[[A-Za-z0-9._-]+\]\s*$/;
    return 0 if $line =~ /^\s*#/;

    my ($key) = $line =~ /^\s*([A-Za-z][A-Za-z0-9_]*)\b/;
    return 0 unless defined($key) && $safe_directives{$file}{$key};

    # Inline comments and quoted values can contain arbitrary credentials.
    return 0 if $line =~ /[#"'\\]/;
    return 0 if $line =~ /(?:password|passwd|passphrase|secret|community|token)/i;
    return 1;
}

sub _mask_secret {
    my ($file, $line, $id) = @_;
    my $token = qr/[^\s#"'\\]+/;
    if ($file eq 'upsd.users' && $line =~ /^(\s*password\s*=\s*)($token)(\s*)$/i) {
        return ("$1" . "PVE-MODS-SECRET-$id" . "$3", $2);
    }
    if ($file eq 'upsmon.conf'
        && $line =~ /^(\s*MONITOR\s+$token\s+\d+\s+$token\s+)($token)(\s+(?:primary|secondary|master|slave)\s*)$/) {
        return ("$1" . "PVE-MODS-SECRET-$id" . "$3", $2);
    }
    return;
}

sub mask_config {
    my ($file, $content) = @_;
    die "Unsupported NUT configuration file\n" unless exists $safe_directives{$file};
    die "Invalid NUT configuration content\n" if !defined($content) || ref($content) || $content =~ /\0/;
    my @lines = split /\n/, $content, -1;
    my (%hidden, %secrets);
    for (my $i = 0; $i <= $#lines; $i++) {
        if ($lines[$i] =~ /^\s*#/) {
            my $start = $i;
            my @block = ($lines[$i]);
            while ($i < $#lines && $lines[$i + 1] =~ /^\s*(?:#.*)?$/) {
                push @block, $lines[++$i];
            }
            $hidden{$start} = join("\n", @block);
            $lines[$start] = "# PVE-MODS-KEEP-$start";
            $lines[$_] = undef for $start + 1 .. $i;
            next;
        }
        my ($visible, $secret) = _mask_secret($file, $lines[$i], $i);
        if (defined $visible) {
            $lines[$i] = $visible;
            $secrets{$i} = $secret;
            next;
        }
        next if _is_visible($file, $lines[$i]);
        $hidden{$i} = $lines[$i];
        $lines[$i] = "# PVE-MODS-KEEP-$i";
    }
    return {
        text => join("\n", grep { defined } @lines),
        digest => sha256_hex($content),
        hidden => \%hidden,
        secrets => \%secrets,
    };
}

sub restore_config {
    my ($file, $original, $edited, $digest, $allow_remove) = @_;
    die "Invalid edited configuration\n" if !defined($edited) || ref($edited) || $edited =~ /\0/;
    die "Configuration is too large\n" if length($edited) > 1024 * 1024;
    my $masked = mask_config($file, $original);
    die "Configuration changed; reload it before saving\n"
        unless defined($digest) && $digest eq $masked->{digest};

    my @lines = split /\n/, $edited, -1;
    my (%seen, %seen_secrets);
    for my $line (@lines) {
        if ($line =~ /PVE-MODS-KEEP-/) {
            die "Invalid hidden-line marker\n" unless $line =~ /^# PVE-MODS-KEEP-(\d+)$/;
            my $id = $1;
            die "Unknown or duplicate hidden-line marker\n"
                unless exists($masked->{hidden}{$id}) && !$seen{$id}++;
            $line = $masked->{hidden}{$id};
            next;
        }
        if ($line =~ /PVE-MODS-SECRET-/) {
            my @ids = $line =~ /PVE-MODS-SECRET-(\d+)/g;
            die "Invalid secret marker\n" unless @ids == 1;
            my $id = $ids[0];
            die "Unknown or duplicate secret marker\n"
                unless exists($masked->{secrets}{$id}) && !$seen_secrets{$id}++;
            my $remaining = $line;
            $remaining =~ s/PVE-MODS-SECRET-\Q$id\E//;
            die "Invalid secret marker\n" if $remaining =~ /PVE-MODS-SECRET-/;
            $line =~ s/PVE-MODS-SECRET-\Q$id\E/$masked->{secrets}{$id}/;
        }
    }
    if (!$allow_remove) {
        for my $id (keys %{$masked->{hidden}}) {
            die "A hidden line was removed; explicitly allow removal to continue\n" unless $seen{$id};
        }
        for my $id (keys %{$masked->{secrets}}) {
            die "A hidden secret was removed; explicitly allow removal to continue\n" unless $seen_secrets{$id};
        }
    }
    return join("\n", @lines);
}

1;
