package PVE::PVEMods::UPS::Manager;

use strict;
use warnings;
use Digest::SHA qw(sha256_hex);
use Errno qw(EAGAIN EINTR EWOULDBLOCK);
use Fcntl qw(:DEFAULT :flock O_NOFOLLOW O_DIRECTORY);
use File::Path qw(make_path);
use File::Temp qw(tempfile);
use IO::Handle;
use JSON::PP;
use MIME::Base64 qw(encode_base64 decode_base64);
use PVE::Tools ();
use Time::HiRes qw(clock_gettime sleep CLOCK_MONOTONIC);

my %files = map { $_ => 1 } qw(nut.conf ups.conf upsd.conf upsd.users upsmon.conf upssched.conf);

sub new {
    my ($class, %args) = @_;
    die "Missing NUT configuration or state directory\n" unless $args{config_dir} && $args{state_dir};
    return bless \%args, $class;
}

sub _filename {
    my ($self, $name) = @_;
    die "Unsupported NUT configuration file\n" unless $files{$name};
    return "$self->{config_dir}/$name";
}

sub _read {
    my ($path, $max) = @_;
    $max //= 1024 * 1024;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or die "Cannot open $path: $!\n";
    my @stat = stat($fh);
    die "Not a regular file: $path\n" unless @stat && -f $fh;
    my $data = '';
    while (1) {
        my $n = sysread($fh, my $chunk, 8192);
        die "Cannot read $path: $!\n" unless defined $n;
        last if !$n;
        $data .= $chunk;
        die "File is too large: $path\n" if length($data) > $max;
    }
    close($fh) or die "Cannot close $path: $!\n";
    return ($data, { mode => $stat[2] & 07777, uid => $stat[4], gid => $stat[5] });
}

sub _atomic {
    my ($path, $data, $metadata) = @_;
    my ($dir) = $path =~ m{^(.*)/[^/]+$};
    my ($fh, $tmp) = tempfile('.pve-mods-ups-XXXXXXXX', DIR => $dir, UNLINK => 0);
    my $ok = eval {
        binmode($fh);
        print {$fh} $data or die "Cannot write temporary NUT file: $!\n";
        $fh->flush or die "Cannot flush temporary NUT file: $!\n";
        $fh->sync or die "Cannot sync temporary NUT file: $!\n";
        chown($metadata->{uid}, $metadata->{gid}, $tmp) == 1 or die "Cannot set NUT file ownership: $!\n";
        chmod($metadata->{mode}, $tmp) == 1 or die "Cannot set NUT file permissions: $!\n";
        close($fh) or die "Cannot close temporary NUT file: $!\n";
        rename($tmp, $path) or die "Cannot replace $path: $!\n";
        sysopen(my $dirfh, $dir, O_RDONLY | O_DIRECTORY) or die "Cannot open $dir for sync: $!\n";
        $dirfh->sync or die "Cannot sync $dir: $!\n";
        close($dirfh) or die "Cannot close $dir: $!\n";
        1;
    };
    my $error = $@;
    if (!$ok) {
        close($fh);
        unlink($tmp);
        die $error;
    }
}

sub _locked {
    my ($self, $code) = @_;
    my $dir = $self->{state_dir};
    make_path($dir, { mode => 0700 }) unless -d $dir;
    my @st = lstat($dir);
    die "Unsafe UPS state directory\n"
        unless @st && -d _ && !-l _ && $st[4] == $> && ($st[2] & 077) == 0;
    sysopen(my $lock, "$dir/lock", O_RDWR | O_CREAT | O_NOFOLLOW, 0600)
        or die "Cannot open UPS configuration lock: $!\n";
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    while (!flock($lock, LOCK_EX | LOCK_NB)) {
        die "Cannot lock UPS configuration: $!\n" unless $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
        die "Another UPS configuration operation is still in progress; try again\n"
            if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        sleep(0.05);
    }
    my $result = eval { $code->() };
    my $error = $@;
    close($lock) or die "Cannot close UPS configuration lock: $!\n";
    die $error if $error;
    return $result;
}

sub _load_json {
    my ($path) = @_;
    return undef if !-e $path && !-l $path;
    my ($data) = _read($path, 8 * 1024 * 1024);
    my $decoded = eval { JSON::PP->new->utf8->decode($data) };
    die "Invalid UPS state file: $path\n" if $@ || ref($decoded) ne 'HASH';
    return $decoded;
}

sub _save_json {
    my ($path, $data) = @_;
    my $json = JSON::PP->new->utf8->canonical->encode($data);
    _atomic($path, $json, { uid => $>, gid => $( + 0, mode => 0600 });
}

sub _pending {
    my ($self) = @_;
    return _load_json("$self->{state_dir}/pending.json") // { files => {} };
}

sub _check_recovery {
    my ($self) = @_;
    die "A previous UPS configuration apply was interrupted; restore it before continuing\n"
        if -e "$self->{state_dir}/recovery.json" || -l "$self->{state_dir}/recovery.json";
}

sub read_config {
    my ($self, $name, $raw) = @_;
    require PVE::PVEMods::UPS::Edit;
    return $self->_locked(sub {
        $self->_check_recovery();
        my ($live) = _read($self->_filename($name));
        my $pending = $self->_pending();
        my $entry = $pending->{files}{$name};
        my $content = $entry ? $entry->{content} : $live;
        my $masked = PVE::PVEMods::UPS::Edit::mask_config($name, $content);
        return {
            text => $raw ? $content : $masked->{text},
            digest => $masked->{digest},
            staged => $entry ? 1 : 0,
            conflict => $entry && sha256_hex($live) ne $entry->{base} ? 1 : 0,
        };
    });
}

sub stage_config {
    my ($self, $name, $text, $digest, $allow_remove, $raw) = @_;
    require PVE::PVEMods::UPS::Edit;
    return $self->_locked(sub {
        $self->_check_recovery();
        my ($live) = _read($self->_filename($name));
        my $pending = $self->_pending();
        my $entry = $pending->{files}{$name};
        die "NUT configuration changed on disk; discard staged changes and reload\n"
            if $entry && sha256_hex($live) ne $entry->{base};
        my $old = $entry ? $entry->{content} : $live;
        my $new;
        if ($raw) {
            die "Invalid edited configuration\n" if !defined($text) || ref($text) || $text =~ /\0/;
            die "Configuration is too large\n" if length($text) > 1024 * 1024;
            die "Configuration changed; reload it before saving\n"
                unless defined($digest) && $digest eq sha256_hex($old);
            $new = $text;
        } else {
            $new = PVE::PVEMods::UPS::Edit::restore_config($name, $old, $text, $digest, $allow_remove);
        }
        if ($name eq 'ups.conf') {
            require PVE::PVEMods::UPS::Config;
            PVE::PVEMods::UPS::Config::parse_ups_conf($new);
        }
        $pending->{files}{$name} = { base => $entry ? $entry->{base} : sha256_hex($live), content => $new };
        _save_json("$self->{state_dir}/pending.json", $pending);
        return 1;
    });
}

sub basic_config {
    my ($self) = @_;
    return $self->_locked(sub {
        $self->_check_recovery();
        my $pending = $self->_pending();
        my (%content, %digest);
        my $staged = keys %{$pending->{files}} ? 1 : 0;
        my $conflict = 0;
        for my $file (qw(nut.conf ups.conf)) {
            my ($live) = _read($self->_filename($file));
            my $entry = $pending->{files}{$file};
            $content{$file} = $entry ? $entry->{content} : $live;
            $digest{$file} = sha256_hex($content{$file});
            $conflict ||= $entry && sha256_hex($live) ne $entry->{base};
        }
        my @modes = $content{'nut.conf'} =~ /^[ \t]*MODE[ \t]*=[ \t]*(?:"(none|standalone|netserver|netclient)"|'(none|standalone|netserver|netclient)'|(none|standalone|netserver|netclient))[ \t]*(?:#.*)?$/gm;
        @modes = grep { defined } @modes;
        die "Cannot display NUT mode safely; use advanced configuration\n"
            unless @modes == 1 && (() = $content{'nut.conf'} =~ /^\s*MODE\b/gm) == 1;
        require PVE::PVEMods::UPS::Config;
        my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($content{'ups.conf'});
        die "A UPS name is not supported by basic configuration; use advanced configuration\n"
            if grep { $_->{name} !~ /\A[A-Za-z0-9._-]{1,64}\z/ } @$devices;
        return {
            mode => $modes[0],
            devices => [map { { name => $_->{name}, driver => $_->{driver} // '', port => $_->{port} // '' } } @$devices],
            nut_digest => $digest{'nut.conf'}, ups_digest => $digest{'ups.conf'},
            staged => $staged ? 1 : 0, conflict => $conflict ? 1 : 0,
        };
    });
}

my @version_tools = (['client', 'upsc', '/usr/bin/upsc'], ['server', 'upsd', '/usr/sbin/upsd']);

sub _tool_version {
    my ($tool) = @_;
    my @lines;
    my $length = 0;
    my $collect = sub {
        $length += length($_[0]);
        die "NUT version output is too large\n" if $length > 4096;
        push @lines, $_[0];
    };
    PVE::Tools::run_command([$tool->[2], '-V'], timeout => 5, outfunc => $collect, errfunc => $collect);
    my $version = join(' ', grep { /\S/ } @lines);
    die "No version returned by NUT $tool->[0]\n" unless length $version;
    return $version;
}

sub version_info {
    my ($self) = @_;
    my %versions;
    $versions{$_->[0]} = _tool_version($_) for @version_tools;
    return \%versions;
}

sub version_check {
    my ($self) = @_;
    my %versions;
    my @errors;
    my $tested = 1;
    for my $tool (@version_tools) {
        my $version;
        my $ok = eval { $version = _tool_version($tool); 1 };
        if (!$ok) {
            my $error = $@ || "Unknown version query error\n";
            $error =~ s/\s+\z//;
            push @errors, "$tool->[0]: $error";
            $version = '';
        }
        $versions{$tool->[0]} = $version;
        $tested = 0 unless $version =~ /\ANetwork UPS Tools \Q$tool->[1]\E 2\.8\.4(?: release)?\z/;
    }
    my $snapshot = { %versions, errors => \@errors };
    return { %$snapshot, tested => $tested, digest => sha256_hex(JSON::PP->new->canonical->utf8->encode($snapshot)) };
}

sub stage_basic {
    my ($self, $mode, $name, $driver, $port, $nut_digest, $ups_digest) = @_;
    die "Invalid NUT mode\n" unless defined($mode) && $mode =~ /\A(?:none|standalone|netserver|netclient)\z/;
    my $has_device = defined($name) || defined($driver) || defined($port);
    if ($has_device) {
        die "Invalid UPS name\n" unless defined($name) && $name =~ /\A[A-Za-z0-9._-]{1,64}\z/;
        die "Invalid NUT driver\n" unless defined($driver) && $driver =~ /\A[A-Za-z0-9_-]{1,64}\z/;
        die "Invalid UPS port\n" unless defined($port) && $port =~ m{\A[A-Za-z0-9_./:-]{1,128}\z};
    }
    return $self->_locked(sub {
        $self->_check_recovery();
        my $pending = $self->_pending();
        my (%live, %old);
        for my $file (qw(nut.conf ups.conf)) {
            ($live{$file}) = _read($self->_filename($file));
            my $entry = $pending->{files}{$file};
            die "NUT configuration changed on disk; discard staged changes and reload\n"
                if $entry && sha256_hex($live{$file}) ne $entry->{base};
            $old{$file} = $entry ? $entry->{content} : $live{$file};
        }
        die "Configuration changed; reload it before saving\n"
            unless defined($nut_digest) && defined($ups_digest)
                && sha256_hex($old{'nut.conf'}) eq $nut_digest && sha256_hex($old{'ups.conf'}) eq $ups_digest;
        my $nut = $old{'nut.conf'};
        my @current_modes = $nut =~ /^[ \t]*MODE[ \t]*=[ \t]*(?:"(none|standalone|netserver|netclient)"|'(none|standalone|netserver|netclient)'|(none|standalone|netserver|netclient))[ \t]*(?:#.*)?$/gm;
        @current_modes = grep { defined } @current_modes;
        die "Cannot safely edit NUT mode; use advanced configuration\n"
            unless @current_modes == 1 && (() = $old{'nut.conf'} =~ /^\s*MODE\b/gm) == 1;
        if ($current_modes[0] ne $mode) {
            $nut =~ s/^([ \t]*MODE[ \t]*=[ \t]*)(?:none|standalone|netserver|netclient|"[A-Za-z]+"|'[A-Za-z]+')([ \t]*(?:#.*)?)$/$1$mode$2/m;
        }
        my $ups = $old{'ups.conf'};
        if ($has_device) {
            require PVE::PVEMods::UPS::Config;
            my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($ups);
            my ($target) = grep { $_->{name} eq $name } @$devices;
            die "UPS no longer exists; reload the configuration\n" unless $target;
            my @lines = split /\n/, $ups, -1;
            my ($in_section, %found);
            for my $line (@lines) {
                if ($line =~ /^\s*\[([^\]\s#]+)\]\s*(?:#.*)?$/) {
                    $in_section = $1 eq $name;
                    next;
                }
                next unless $in_section;
                if ($line =~ /^\s*(driver|port)\s*=/) {
                    my $key = $1;
                    my $value = $key eq 'driver' ? $driver : $port;
                    $found{$key}++;
                    next if defined($target->{$key}) && $target->{$key} eq $value;
                    die "Cannot safely edit UPS $key; use advanced configuration\n"
                        unless $line =~ s/^(\s*\Q$key\E\s*=\s*)(?:"(?:[^"\\]|\\["\\])*"|[^\s#"'\\]+)(\s*(?:#.*)?)$/$1$value$2/;
                }
            }
            die "UPS driver or port is missing or ambiguous; use advanced configuration\n"
                unless ($found{driver} // 0) == 1 && ($found{port} // 0) == 1;
            $ups = join("\n", @lines);
        }
        my %updated = ('nut.conf' => $nut, 'ups.conf' => $ups);
        _validate({ files => { map { $_ => { content => $updated{$_} } } keys %updated } });
        for my $file (keys %updated) {
            next if $updated{$file} eq $old{$file};
            my $entry = $pending->{files}{$file};
            $pending->{files}{$file} = { base => $entry ? $entry->{base} : sha256_hex($live{$file}), content => $updated{$file} };
        }
        _save_json("$self->{state_dir}/pending.json", $pending) if grep { $updated{$_} ne $old{$_} } keys %updated;
        return 1;
    });
}

sub _require_local_mode {
    my ($nut) = @_;
    my @modes = $nut =~ /^[ \t]*MODE[ \t]*=[ \t]*(?:"(none|standalone|netserver|netclient)"|'(none|standalone|netserver|netclient)'|(none|standalone|netserver|netclient))[ \t]*(?:#.*)?$/gm;
    @modes = grep { defined } @modes;
    die "Stage standalone or server mode before adding a local UPS\n"
        unless @modes == 1 && (() = $nut =~ /^\s*MODE\b/gm) == 1
            && $modes[0] =~ /\A(?:standalone|netserver)\z/;
}

sub stage_device {
    my ($self, $name, $driver, $port, $nut_digest, $ups_digest, $vendorid, $productid, $serial, $desc, $vendor, $product) = @_;
    die "Invalid UPS name\n" unless defined($name) && $name =~ /\A[A-Za-z0-9._-]{1,64}\z/;
    die "Invalid NUT driver\n" unless defined($driver) && $driver =~ /\A[A-Za-z0-9_-]{1,64}\z/;
    die "Invalid UPS port\n" unless defined($port) && $port =~ m{\A[A-Za-z0-9_./:-]{1,128}\z};
    my %extra = (vendorid => $vendorid // '', productid => $productid // '', serial => $serial // '',
        desc => $desc // '', vendor => $vendor // '', product => $product // '');
    for my $key (keys %extra) {
        die "Invalid UPS $key\n"
            if ref($extra{$key}) || length($extra{$key}) > 2048 || $extra{$key} =~ /[\x00-\x1f\x7f]/;
    }
    return $self->_locked(sub {
        $self->_check_recovery();
        my $pending = $self->_pending();
        my (%live, %old);
        for my $file (qw(nut.conf ups.conf)) {
            ($live{$file}) = _read($self->_filename($file));
            my $entry = $pending->{files}{$file};
            die "NUT configuration changed on disk; discard staged changes and reload\n"
                if $entry && sha256_hex($live{$file}) ne $entry->{base};
            $old{$file} = $entry ? $entry->{content} : $live{$file};
        }
        die "Configuration changed; reload it before saving\n"
            unless defined($nut_digest) && defined($ups_digest)
                && sha256_hex($old{'nut.conf'}) eq $nut_digest && sha256_hex($old{'ups.conf'}) eq $ups_digest;
        _require_local_mode($old{'nut.conf'});
        require PVE::PVEMods::UPS::Config;
        my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($old{'ups.conf'});
        die "Only one local UPS is supported; resolve existing UPS entries in advanced configuration\n" if @$devices;
        my $new = $old{'ups.conf'};
        $new .= "\n" if length($new) && $new !~ /\n\z/;
        $new .= "\n[$name]\n    driver = $driver\n    port = $port\n";
        for my $key (qw(vendorid productid serial vendor product desc)) {
            next unless length $extra{$key};
            my $value = $extra{$key};
            $value =~ s/(["\\])/\\$1/g;
            $new .= qq{    $key = "$value"\n};
        }
        die "Configuration is too large\n" if length($new) > 1024 * 1024;
        _validate({ files => { 'ups.conf' => { content => $new } } });
        my $entry = $pending->{files}{'ups.conf'};
        $pending->{files}{'ups.conf'} = {
            base => $entry ? $entry->{base} : sha256_hex($live{'ups.conf'}), content => $new,
        };
        _save_json("$self->{state_dir}/pending.json", $pending);
        return 1;
    });
}

sub scan_usb {
    my ($self) = @_;
    my $basic = $self->basic_config();
    die "USB discovery is available only in standalone or server mode\n"
        unless $basic->{mode} =~ /\A(?:standalone|netserver)\z/;
    die "NUT configuration changed on disk; discard staged changes and reload\n" if $basic->{conflict};
    my (@capabilities, @output, @warnings);
    my $size = 0;
    my $collector = sub {
        my ($target) = @_;
        return sub {
            $size += length($_[0]);
            die "NUT scanner output is too large\n" if $size > 65536;
            push @$target, $_[0];
        };
    };
    PVE::Tools::run_command(['/usr/bin/nut-scanner', '-a'], timeout => 10,
        outfunc => $collector->(\@capabilities), errfunc => $collector->(\@warnings));
    die "NUT USB scanning is unavailable on this node\n" unless grep { /^\s*USB\s*$/ } @capabilities;
    @warnings = ();
    PVE::Tools::run_command(['/usr/bin/nut-scanner', '-q', '-U', '-N'], timeout => 30,
        outfunc => $collector->(\@output), errfunc => $collector->(\@warnings));
    require PVE::PVEMods::UPS::Config;
    my $text = join("\n", @output);
    PVE::PVEMods::UPS::Config::parse_ups_conf($text);
    my @results;
    my $device;
    my %allowed = map { $_ => 1 } qw(vendorid productid serial vendor product);
    my %seen;
    for my $line (split /\n/, $text) {
        next if $line =~ /^\s*(?:#.*)?$/;
        if ($line =~ /^\s*\[([^\]\s#]+)\]\s*(?:#.*)?$/) {
            my $scan_name = $1;
            die "Invalid NUT scanner device name\n" unless $scan_name =~ /\A[A-Za-z0-9._-]{1,64}\z/;
            $device = { name => $scan_name };
            push @results, $device;
            %seen = ();
            next;
        }
        die "Unexpected NUT scanner output\n" unless $device && $line =~ /^\s*([A-Za-z][A-Za-z0-9_]*)\s*=\s*(.*)$/;
        my ($key, $raw) = ($1, $2);
        die "Unsupported NUT scanner field $key\n"
            unless $allowed{$key} || $key eq 'driver' || $key eq 'port';
        die "Duplicate NUT scanner field\n" if $seen{$key}++;
        my $value = PVE::PVEMods::UPS::Config::_value($raw, 0);
        die "Invalid NUT scanner field\n" if length($value) > 2048 || $value =~ /[\x00-\x1f\x7f]/;
        $device->{$key} = $value;
    }
    for my $item (@results) {
        die "Incomplete NUT scanner result\n"
            unless ($item->{driver} // '') =~ /\A[A-Za-z0-9_-]{1,64}\z/
                && ($item->{port} // '') =~ m{\A[A-Za-z0-9_./:-]{1,128}\z};
        $item->{$_} //= '' for keys %allowed;
    }
    return { devices => \@results, warnings => \@warnings };
}

my %option_groups = (
    server => { file => 'upsd.conf', scalar => [qw(MAXAGE MAXCONN)], list => 'LISTEN' },
    timing => { file => 'upsmon.conf', scalar => [qw(MINSUPPLIES POLLFREQ POLLFREQALERT DEADTIME FINALDELAY HOSTSYNC)] },
    notifications => { file => 'upsmon.conf', scalar => [], list => 'NOTIFYFLAG' },
    device => { file => 'ups.conf', scalar => [qw(pollinterval pollfreq)], section => 1 },
    device_setup => { file => 'ups.conf', scalar => [qw(lbrb_log_delay_sec)],
        text => [qw(driver port desc vendorid productid serial vendor product override.battery.mfr.date)],
        flags => [qw(pollonly lbrb_log_delay_without_calibrating onlinedischarge_calibration)],
        virtual => ['OTHER_OVERRIDES'], section => 1 },
    thresholds => { file => 'ups.conf', scalar => [qw(override.battery.charge.low override.battery.runtime.low)],
        flag => 'ignorelb', section => 1 },
    shutdown_host => { file => 'upsmon.conf', scalar => [], text => [qw(SHUTDOWNCMD POWERDOWNFLAG)],
        virtual => ['LOCAL_SHUTDOWN'] },
    shutdown_ups => { file => 'ups.conf', scalar => [], signed => [qw(sdorder offdelay ondelay)],
        text => [qw(sdcommands)], section => 1 },
);

sub _option_keys {
    my ($spec) = @_;
    return (@{$spec->{scalar}}, @{$spec->{signed} // []}, @{$spec->{text} // []},
        $spec->{list} // (), $spec->{flag} // (), @{$spec->{flags} // []});
}

my %common_overrides = map { $_ => 1 } qw(
    override.battery.charge.low override.battery.runtime.low override.battery.mfr.date
);

sub _extra_overrides {
    my ($text) = @_;
    require PVE::PVEMods::UPS::Config;
    die "Other overrides are too large\n" if length($text) > 8192;
    my (@entries, %seen);
    for my $line (split /\n/, $text) {
        next if $line =~ /^[ \t]*$/;
        die "Enter one override.variable = value per line\n"
            if $line =~ /[\x00-\x08\x0b-\x1f\x7f]/
                || $line !~ /^[ \t]*(override\.[A-Za-z0-9_.-]+)[ \t]*=[ \t]*(.*)$/;
        my ($key, $raw) = ($1, $2);
        die "Use the dedicated field for $key\n" if $common_overrides{$key};
        die "Duplicate $key override\n" if $seen{$key}++;
        my $value = PVE::PVEMods::UPS::Config::_value($raw, 0);
        die "Override $key requires a value\n" if $value eq '';
        push @entries, { key => $key, line => $line };
    }
    return \@entries;
}

sub _shutdown_state {
    my ($lines, $indices, $values) = @_;
    my @markers = grep { $lines->[$_] =~ /^[ \t]*#[ \t]*PVE-MODS-UPS-LOCAL-SHUTDOWN\b/ } 0 .. $#$lines;
    die "Invalid local shutdown marker; use advanced configuration\n" if @markers > 1;
    return ('1', undef, undef) unless @markers;
    my $marker = $lines->[$markers[0]];
    die "Invalid local shutdown marker; use advanced configuration\n"
        unless $marker =~ /^# PVE-MODS-UPS-LOCAL-SHUTDOWN (-|[A-Za-z0-9+\/]+={0,2})$/;
    my $encoded = $1;
    my $original = $encoded eq '-' ? '' : decode_base64($encoded);
    die "Invalid local shutdown marker; use advanced configuration\n"
        if ($encoded ne '-' && encode_base64($original, '') ne $encoded)
            || length($original) > 4096 || $original =~ /[\r\n\0]/;
    die "Local shutdown marker does not match the shutdown command; use advanced configuration\n"
        unless @{$indices->{SHUTDOWNCMD} // []} == 1
            && $indices->{SHUTDOWNCMD}[0] == $markers[0] + 1
            && $values->{SHUTDOWNCMD} eq '/bin/true'
            && $lines->[$indices->{SHUTDOWNCMD}[0]] !~ /#/;
    my ($spec, $saved_lines, $saved_indices) = _option_lines('shutdown_host', $original, undef);
    die "Invalid saved shutdown command; use advanced configuration\n"
        if $original ne '' && @{$saved_indices->{SHUTDOWNCMD} // []} != 1;
    my $saved = _option_values($spec, $saved_lines, $saved_indices);
    $values->{SHUTDOWNCMD} = $saved->{SHUTDOWNCMD};
    return ('0', $markers[0], $original);
}

sub _option_lines {
    my ($group, $content, $name) = @_;
    my $spec = $option_groups{$group} // die "Unsupported NUT settings group\n";
    my @lines = split /\n/, $content, -1;
    my %indices;
    my $selected = !$spec->{section};
    my $found_section = 0;
    if ($spec->{section}) {
        die "Invalid UPS name\n" unless defined($name) && $name =~ /\A[A-Za-z0-9._-]{1,64}\z/;
        require PVE::PVEMods::UPS::Config;
        my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($content);
        $found_section = scalar grep { $_->{name} eq $name } @$devices;
        die "UPS no longer exists; reload settings\n" unless $found_section == 1;
    }
    my %allowed = map { $_ => 1 } _option_keys($spec);
    for my $i (0 .. $#lines) {
        if ($spec->{section} && $lines[$i] =~ /^[ \t]*\[([^\]\s#]+)\][ \t]*(?:#.*)?$/) {
            $selected = $1 eq $name;
            next;
        }
        next unless $selected;
        if ($group eq 'device_setup' && $lines[$i] =~ /^[ \t]*override\./) {
            my ($override) = $lines[$i] =~ /^[ \t]*(override\.[A-Za-z0-9_.-]+)(?=[ \t=]|$)/;
            die "Unsupported override syntax; use advanced configuration\n" unless defined $override;
            push @{$indices{OTHER_OVERRIDES}}, $i unless $common_overrides{$override};
            next unless $allowed{$override};
        }
        my ($key) = $lines[$i] =~ /^[ \t]*([A-Za-z][A-Za-z0-9_.]*)\b/;
        next unless defined($key) && $allowed{$key};
        push @{$indices{$key}}, $i;
    }
    return ($spec, \@lines, \%indices);
}

sub _option_values {
    my ($spec, $lines, $indices) = @_;
    my %values;
    my %text = map { $_ => 1 } @{$spec->{text} // []};
    my %signed = map { $_ => 1 } @{$spec->{signed} // []};
    my %flags = map { $_ => 1 } ($spec->{flag} // (), @{$spec->{flags} // []});
    for my $key (_option_keys($spec)) {
        my @indices = @{$indices->{$key} // []};
        die "Duplicate $key directives require advanced configuration\n"
            if $key ne ($spec->{list} // '') && @indices > 1;
        if ($flags{$key}) {
            die "Unsupported $key syntax; use advanced configuration\n"
                if @indices && $lines->[$indices[0]] !~ /^[ \t]*\Q$key\E(?:[ \t]*=[ \t]*1)?[ \t]*(?:#.*)?$/;
            $values{$key} = @indices ? '1' : '0';
            next;
        }
        my @values;
        for my $i (@indices) {
            my $separator = $spec->{section} ? qr/[ \t]*=[ \t]*/ : qr/[ \t]+/;
            if ($text{$key}) {
                die "Unsupported $key syntax; use advanced configuration\n"
                    unless $lines->[$i] =~ /^[ \t]*\Q$key\E$separator(?:"((?:[^"\\\r\n]|\\["\\])*)"|([^\s#"'\\]+))[ \t]*(?:#.*)?$/;
                my $value = defined($1) ? $1 : $2;
                $value =~ s/\\(["\\])/$1/g;
                die "Unsupported $key value; use advanced configuration\n" if $value eq '';
                push @values, $value;
                next;
            }
            die "Unsupported $key syntax; use advanced configuration\n"
                unless $lines->[$i] =~ /^[ \t]*\Q$key\E$separator([^#\r\n]*?)[ \t]*(?:#.*)?$/;
            my $value = $1;
            $value =~ s/[ \t]+$//;
            die "Unsupported $key syntax; use advanced configuration\n" if $value eq '';
            die "Unsupported $key value; use advanced configuration\n"
                if $key ne ($spec->{list} // '')
                    && ($value !~ ($signed{$key} ? qr/\A(?:-1|\d{1,7})\z/ : qr/\A\d{1,7}\z/) || $value > 1000000);
            die "Unsupported $key value; use advanced configuration\n"
                if $key eq 'override.battery.charge.low' && $value > 100;
            push @values, $value;
        }
        $values{$key} = join("\n", @values);
    }
    return \%values;
}

sub option_config {
    my ($self, $group, $name) = @_;
    my $spec = $option_groups{$group} // die "Unsupported NUT settings group\n";
    return $self->_locked(sub {
        $self->_check_recovery();
        my ($live) = _read($self->_filename($spec->{file}));
        my $pending = $self->_pending();
        my $entry = $pending->{files}{$spec->{file}};
        my $content = $entry ? $entry->{content} : $live;
        my ($parsed, $lines, $indices) = _option_lines($group, $content, $name);
        my $values = _option_values($parsed, $lines, $indices);
        $values->{LOCAL_SHUTDOWN} = (_shutdown_state($lines, $indices, $values))[0] if $group eq 'shutdown_host';
        if ($group eq 'device_setup') {
            my $text = join("\n", map { $lines->[$_] } @{$indices->{OTHER_OVERRIDES} // []});
            _extra_overrides($text);
            $values->{OTHER_OVERRIDES} = $text;
            $values->{new_name} = $name;
        }
        my $monitor_digest;
        if ($group eq 'device_setup') {
            my ($monitor_live) = _read($self->_filename('upsmon.conf'));
            my $monitor_entry = $pending->{files}{'upsmon.conf'};
            die "NUT monitor configuration changed on disk; discard staged changes and reload\n"
                if $monitor_entry && sha256_hex($monitor_live) ne $monitor_entry->{base};
            $monitor_digest = sha256_hex($monitor_entry ? $monitor_entry->{content} : $monitor_live);
        }
        return {
            fields => [map { { key => $_, value => $values->{$_} } }
                (_option_keys($parsed), @{$parsed->{virtual} // []}, $group eq 'device_setup' ? ('new_name') : ())],
            digest => sha256_hex($content), staged => $entry ? 1 : 0,
            $group eq 'device_setup' ? (monitor_digest => $monitor_digest) : (),
            conflict => $entry && sha256_hex($live) ne $entry->{base} ? 1 : 0,
        };
    });
}

sub stage_options {
    my ($self, $group, $name, $digest, $encoded, $create, $nut_digest) = @_;
    my $spec = $option_groups{$group} // die "Unsupported NUT settings group\n";
    die "Invalid UPS creation request\n" if $create && ($group ne 'device_setup' || defined($name));
    die "Invalid settings data\n" if !defined($encoded) || ref($encoded) || length($encoded) > 32768;
    my $values = eval { JSON::PP->new->decode($encoded) };
    die "Invalid settings data\n" if $@ || ref($values) ne 'HASH';
    my $new_name = delete $values->{new_name};
    my $monitor_digest = delete $values->{monitor_digest};
    die "Invalid UPS rename\n" if $group ne 'device_setup' && (defined($new_name) || defined($monitor_digest));
    if (defined $new_name) {
        die "Invalid UPS name\n" if ref($new_name) || $new_name !~ /\A[A-Za-z0-9._-]{1,64}\z/;
    }
    my %allowed = map { $_ => 1 } (_option_keys($spec), @{$spec->{virtual} // []});
    my %text = map { $_ => 1 } @{$spec->{text} // []};
    my %signed = map { $_ => 1 } @{$spec->{signed} // []};
    my %flags = map { $_ => 1 } ($spec->{flag} // (), @{$spec->{flags} // []});
    die "Invalid settings fields\n" if grep { !$allowed{$_} } keys %$values;
    die "Missing settings fields\n" if grep {
        !exists($values->{$_}) && !($group eq 'device_setup' && ($_ eq 'driver' || $_ eq 'port'))
    } keys %allowed;
    for my $key (keys %allowed) {
        next unless exists $values->{$key};
        my $value = $values->{$key};
        die "Invalid $key value\n" if !defined($value) || ref($value) || length($value) > 8192 || $value =~ /[\0\r]/;
        if ($key eq 'OTHER_OVERRIDES') {
            _extra_overrides($value);
        } elsif ($flags{$key} || $key eq 'LOCAL_SHUTDOWN') {
            die "Invalid $key value\n" unless $value eq '0' || $value eq '1';
        } elsif ($text{$key}) {
            die "Invalid $key value\n" if length($value) > 2048 || $value =~ /[\x00-\x1f\x7f]/;
            die "Invalid NUT driver\n" if $key eq 'driver' && $value !~ /\A[A-Za-z0-9_-]{1,64}\z/;
            die "Invalid UPS port\n" if $key eq 'port' && $value !~ m{\A[A-Za-z0-9_./:-]{1,128}\z};
            die "POWERDOWNFLAG must be an absolute path or blank\n"
                if $key eq 'POWERDOWNFLAG' && $value ne '' && $value !~ m{\A/};
            die "Invalid UPS shutdown command list\n"
                if $key eq 'sdcommands' && $value ne ''
                    && $value !~ /\A[A-Za-z0-9._-]+(?:,[A-Za-z0-9._-]+)*\z/;
        } elsif ($key ne ($spec->{list} // '')) {
            die "Invalid $key value; use an allowed integer or leave it blank\n"
                unless $value eq ''
                    || ($value =~ ($signed{$key} ? qr/\A(?:-1|\d{1,7})\z/ : qr/\A\d{1,7}\z/) && $value <= 1000000);
            die "Battery charge threshold must be between 0 and 100 percent\n"
                if $key eq 'override.battery.charge.low' && $value ne '' && $value > 100;
        } elsif ($key eq 'LISTEN') {
            for my $line (grep { length } split /\n/, $value) {
                die "Invalid LISTEN entry; enter one address and optional port per line\n"
                    unless $line =~ /\A(?:[A-Za-z0-9._:%-]+|\*)(?:[ \t]+([0-9]{1,5}))?\z/
                        && (!defined($1) || ($1 >= 1 && $1 <= 65535));
            }
        } else {
            my %types = map { $_ => 1 } qw(ONLINE ONBATT LOWBATT FSD COMMOK COMMBAD SHUTDOWN REPLBATT NOCOMM NOPARENT CAL NOTCAL OFF NOTOFF BYPASS NOTBYPASS ECO NOTECO ALARM NOTALARM OVER NOTOVER TRIM NOTTRIM BOOST NOTBOOST OTHER NOTOTHER SUSPEND_STARTING SUSPEND_FINISHED);
            my %seen;
            for my $line (grep { length } split /\n/, $value) {
                die "Invalid NOTIFYFLAG entry\n" unless $line =~ /\A([A-Z_]+)[ \t]+([A-Z+]+)\z/ && $types{$1} && !$seen{$1}++;
                my @flags = split /\+/, $2, -1;
                my %flags;
                die "Invalid NOTIFYFLAG actions\n"
                    if grep { !/^(?:SYSLOG|WALL|EXEC|IGNORE)$/ || $flags{$_}++ } @flags;
                die "IGNORE cannot be combined with other notification actions\n" if $flags{IGNORE} && @flags > 1;
            }
        }
    }
    return $self->_locked(sub {
        $self->_check_recovery();
        my ($live) = _read($self->_filename($spec->{file}));
        my $pending = $self->_pending();
        my $entry = $pending->{files}{$spec->{file}};
        die "NUT configuration changed on disk; discard staged changes and reload\n"
            if $entry && sha256_hex($live) ne $entry->{base};
        my $old = $entry ? $entry->{content} : $live;
        die "Configuration changed; reload it before saving\n" unless defined($digest) && sha256_hex($old) eq $digest;
        my $original = $old;
        if ($create) {
            die "Invalid UPS creation request\n" unless defined($new_name);
            require PVE::PVEMods::UPS::Config;
            my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($old);
            die "Only one local UPS is supported; resolve existing UPS entries in advanced configuration\n" if @$devices;
            my ($nut_live) = _read($self->_filename('nut.conf'));
            my $nut_entry = $pending->{files}{'nut.conf'};
            die "NUT configuration changed on disk; discard staged changes and reload\n"
                if $nut_entry && sha256_hex($nut_live) ne $nut_entry->{base};
            my $nut = $nut_entry ? $nut_entry->{content} : $nut_live;
            die "Configuration changed; reload it before saving\n"
                unless defined($nut_digest) && sha256_hex($nut) eq $nut_digest;
            _require_local_mode($nut);
            die "UPS driver and port are required\n" unless exists($values->{driver}) && exists($values->{port});
            $name = $new_name;
            $old .= "\n" if length($old) && $old !~ /\n\z/;
            $old .= "\n[$name]\n    driver = $values->{driver}\n    port = $values->{port}\n";
        }
        my ($parsed, $lines, $indices) = _option_lines($group, $old, $name);
        my $current = _option_values($parsed, $lines, $indices);
        if ($group eq 'device_setup') {
            for my $key (qw(driver port)) {
                $values->{$key} = $current->{$key} unless exists $values->{$key};
            }
        }
        my ($marker_index, $original_line);
        if ($group eq 'shutdown_host') {
            ($current->{LOCAL_SHUTDOWN}, $marker_index, $original_line) = _shutdown_state($lines, $indices, $current);
        }
        my @changes;
        if ($group eq 'device_setup') {
            my @existing = @{$indices->{OTHER_OVERRIDES} // []};
            my $old_overrides = _extra_overrides(join("\n", map { $lines->[$_] } @existing));
            my $new_overrides = _extra_overrides($values->{OTHER_OVERRIDES});
            my %new = map { $_->{key} => $_->{line} } @$new_overrides;
            my %old = map { $_->{key} => 1 } @$old_overrides;
            for my $i (0 .. $#existing) {
                my $key = $old_overrides->[$i]{key};
                my @replacement = exists($new{$key}) ? ($new{$key}) : ();
                next if @replacement && $replacement[0] eq $lines->[$existing[$i]];
                push @changes, { first => $existing[$i], indices => [$existing[$i]], lines => \@replacement };
            }
            my @added = map { $_->{line} } grep { !$old{$_->{key}} } @$new_overrides;
            if (@added) {
                my ($section) = grep { $lines->[$_] =~ /^[ \t]*\[\Q$name\E\][ \t]*(?:#.*)?$/ } 0 .. $#$lines;
                push @changes, { first => $section + 1, indices => [], lines => \@added };
            }
        }
        for my $key (keys %allowed) {
            next if $key eq 'LOCAL_SHUTDOWN' || $key eq 'OTHER_OVERRIDES';
            if ($key eq 'SHUTDOWNCMD' && $group eq 'shutdown_host') {
                next if $values->{$key} eq $current->{$key}
                    && $values->{LOCAL_SHUTDOWN} eq $current->{LOCAL_SHUTDOWN};
                my @existing = @{$indices->{$key} // []};
                die "Cannot replace $key with inline comments; use advanced configuration\n"
                    if $current->{LOCAL_SHUTDOWN} eq '1' && grep { $lines->[$_] =~ /#/ } @existing;
                my $saved_line;
                if ($values->{$key} eq $current->{$key}) {
                    $saved_line = defined($original_line) ? $original_line : (@existing ? $lines->[$existing[0]] : '');
                } else {
                    my $value = $values->{$key};
                    $value =~ s/(["\\])/\\$1/g;
                    $saved_line = length($value) ? qq{SHUTDOWNCMD "$value"} : '';
                }
                push @existing, $marker_index if defined $marker_index;
                @existing = sort { $a <=> $b } @existing;
                my @new = $saved_line eq '' ? () : ($saved_line);
                if ($values->{LOCAL_SHUTDOWN} eq '0') {
                    my $encoded_line = $saved_line eq '' ? '-' : encode_base64($saved_line, '');
                    @new = ("# PVE-MODS-UPS-LOCAL-SHUTDOWN $encoded_line", 'SHUTDOWNCMD "/bin/true"');
                }
                my $insert = @existing ? $existing[0] : scalar(@$lines) - ($lines->[-1] eq '' ? 1 : 0);
                push @changes, { first => $insert, indices => \@existing, lines => \@new };
                next;
            }
            next if $values->{$key} eq $current->{$key};
            my @existing = @{$indices->{$key} // []};
            if ($group eq 'device_setup' && ($key eq 'driver' || $key eq 'port')) {
                die "UPS $key is missing or ambiguous; use advanced configuration\n" unless @existing == 1;
                my $line = $lines->[$existing[0]];
                my $value = $values->{$key};
                die "Cannot safely edit UPS $key; use advanced configuration\n"
                    unless $line =~ s/^([ \t]*\Q$key\E[ \t]*=[ \t]*)(?:"(?:[^"\\]|\\["\\])*"|[^\s#"'\\]+)([ \t]*(?:#.*)?)$/$1$value$2/;
                push @changes, { first => $existing[0], indices => \@existing, lines => [$line] };
                next;
            }
            die "Cannot replace $key with inline comments; use advanced configuration\n"
                if grep { $lines->[$_] =~ /#/ } @existing;
            my @new;
            if ($flags{$key}) {
                @new = ($key) if $values->{$key} eq '1';
            } elsif ($text{$key}) {
                if (length $values->{$key}) {
                    my $value = $values->{$key};
                    $value =~ s/(["\\])/\\$1/g;
                    @new = ($key . ($spec->{section} ? ' = ' : ' ') . qq{"$value"});
                }
            } else {
                @new = map { $key . ($spec->{section} ? ' = ' : ' ') . $_ }
                    grep { length } split /\n/, $values->{$key};
            }
            if (@existing) {
                push @changes, { first => $existing[0], indices => \@existing, lines => \@new };
            } elsif (@new) {
                my $insert = scalar(@$lines);
                $insert-- if $insert && $lines->[-1] eq '';
                if ($spec->{section}) {
                    for my $i (0 .. $#$lines) {
                        next unless $lines->[$i] =~ /^[ \t]*\[\Q$name\E\][ \t]*(?:#.*)?$/;
                        $insert = $i + 1;
                        last;
                    }
                }
                push @changes, { first => $insert, indices => [], lines => \@new };
            }
        }
        for my $change (sort { $b->{first} <=> $a->{first} || @{$b->{indices}} <=> @{$a->{indices}} } @changes) {
            splice @$lines, $_, 1 for reverse @{$change->{indices}};
            splice @$lines, $change->{first}, 0, @{$change->{lines}};
        }
        my ($monitor_live, $monitor_new, $monitor_entry);
        if (defined($new_name) && $new_name ne $name) {
            my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($old);
            die "UPS name already exists\n" if grep { $_->{name} eq $new_name } @$devices;
            ($monitor_live) = _read($self->_filename('upsmon.conf'));
            $monitor_entry = $pending->{files}{'upsmon.conf'};
            die "NUT monitor configuration changed on disk; discard staged changes and reload\n"
                if $monitor_entry && sha256_hex($monitor_live) ne $monitor_entry->{base};
            my $monitor_old = $monitor_entry ? $monitor_entry->{content} : $monitor_live;
            die "Monitor configuration changed; reload settings before renaming\n"
                unless defined($monitor_digest) && !ref($monitor_digest) && sha256_hex($monitor_old) eq $monitor_digest;
            my @monitor_lines = split /\n/, $monitor_old, -1;
            my %systems;
            my $token = qr/[^\s#"'\\]+/;
            for my $line (@monitor_lines) {
                next unless $line =~ /^[ \t]*MONITOR\b/;
                die "Unsupported MONITOR syntax; use advanced configuration\n"
                    unless $line =~ /^([ \t]*MONITOR[ \t]+)($token)([ \t]+\d{1,3}[ \t]+[A-Za-z0-9_.-]{1,64}[ \t]+$token[ \t]+(?:primary|secondary|master|slave)[ \t]*(?:#.*)?)$/;
                my ($prefix, $system, $suffix) = ($1, $2, $3);
                die "Unsupported MONITOR system; use advanced configuration\n"
                    unless $system =~ /\A[A-Za-z0-9_.:@\[\]-]{1,128}\z/;
                $system =~ s/^\Q$name\E(?=$|\@(?i:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?$)/$new_name/;
                die "UPS rename would create a duplicate MONITOR system\n" if $systems{$system}++;
                $line = $prefix . $system . $suffix;
            }
            $monitor_new = join("\n", @monitor_lines);
            for my $line (@$lines) {
                $line =~ s/^([ \t]*\[)\Q$name\E(\][ \t]*(?:#.*)?)$/$1$new_name$2/;
            }
        }
        my $new = join("\n", @$lines);
        if ($new ne $original) {
            if ($spec->{file} eq 'ups.conf') {
                require PVE::PVEMods::UPS::Config;
                PVE::PVEMods::UPS::Config::parse_ups_conf($new);
                if ($create) {
                    die "Configuration is too large\n" if length($new) > 1024 * 1024;
                    _validate({ files => { 'ups.conf' => { content => $new } } });
                }
            }
            $pending->{files}{$spec->{file}} = { base => $entry ? $entry->{base} : sha256_hex($live), content => $new };
            if (defined($monitor_new) && $monitor_new ne ($monitor_entry ? $monitor_entry->{content} : $monitor_live)) {
                $pending->{files}{'upsmon.conf'} = {
                    base => $monitor_entry ? $monitor_entry->{base} : sha256_hex($monitor_live), content => $monitor_new,
                };
            }
            _save_json("$self->{state_dir}/pending.json", $pending);
        }
        return 1;
    });
}

sub monitor_config {
    my ($self) = @_;
    return $self->_locked(sub {
        $self->_check_recovery();
        my ($live) = _read($self->_filename('upsmon.conf'));
        my $pending = $self->_pending();
        my $entry = $pending->{files}{'upsmon.conf'};
        my $content = $entry ? $entry->{content} : $live;
        my (@monitors, %seen);
        for my $line (split /\n/, $content) {
            next unless $line =~ /^[ \t]*MONITOR\b/;
            my $token = qr/[^\s#"'\\]+/;
            die "Unsupported MONITOR syntax; use advanced configuration\n"
                unless $line =~ /^[ \t]*MONITOR[ \t]+($token)[ \t]+(\d{1,3})[ \t]+([A-Za-z0-9_.-]{1,64})[ \t]+$token[ \t]+(primary|secondary|master|slave)[ \t]*(?:#.*)?$/;
            my ($system, $power, $username, $role) = ($1, $2, $3, $4);
            die "Unsupported or duplicate MONITOR system; use advanced configuration\n"
                unless $system =~ /\A[A-Za-z0-9_.:@\[\]-]{1,128}\z/ && !$seen{$system}++;
            $role = 'primary' if $role eq 'master';
            $role = 'secondary' if $role eq 'slave';
            push @monitors, { system => $system, power => int($power), username => $username, role => $role };
        }
        return {
            monitors => \@monitors, digest => sha256_hex($content), staged => $entry ? 1 : 0,
            conflict => $entry && sha256_hex($live) ne $entry->{base} ? 1 : 0,
        };
    });
}

sub _server_users {
    my ($content) = @_;
    my @lines = split /\n/, $content, -1;
    my (@users, %seen);
    my $user;
    for my $i (0 .. $#lines) {
        my $line = $lines[$i];
        next if $line =~ /^[ \t]*(?:#.*)?$/;
        if ($line =~ /^[ \t]*\[([A-Za-z0-9_.-]{1,64})\][ \t]*(?:#.*)?$/) {
            die "Duplicate NUT user section; use advanced configuration\n" if $seen{$1}++;
            $user->{end} = $i if $user;
            $user = { username => $1, start => $i, role => 'none', allow_set => 0,
                allow_fsd => 0, commands => [], indices => {} };
            push @users, $user;
            next;
        }
        die "Unsupported NUT user section; use advanced configuration\n"
            if $line =~ /^[ \t]*\[/;
        next unless $user;
        my ($key) = $line =~ /^[ \t]*(password|upsmon|actions|instcmds)\b/i;
        next unless $key;
        $key = lc $key;
        push @{$user->{indices}{$key}}, $i;
        if ($key eq 'password') {
            die "Unsupported or duplicate NUT password directive; use advanced configuration\n"
                if @{$user->{indices}{$key}} > 1 || $line !~ /^[ \t]*password[ \t]*=[ \t]*[^\s#]/i;
            next;
        }
        my $separator = $key eq 'upsmon' ? qr/(?:[ \t]*=[ \t]*|[ \t]+)/ : qr/[ \t]*=[ \t]*/;
        die "Unsupported NUT user directive; use advanced configuration\n"
            unless $line =~ /^[ \t]*\Q$key\E$separator([A-Za-z0-9_.-]+)[ \t]*(?:#.*)?$/i;
        my $value = lc $1;
        if ($key eq 'upsmon') {
            die "Unsupported or duplicate NUT monitoring role; use advanced configuration\n"
                if @{$user->{indices}{$key}} > 1 || $value !~ /\A(?:primary|secondary|master|slave)\z/;
            $user->{role} = $value eq 'master' ? 'primary' : $value eq 'slave' ? 'secondary' : $value;
        } elsif ($key eq 'actions') {
            die "Unsupported or duplicate NUT user action; use advanced configuration\n"
                unless ($value eq 'set' || $value eq 'fsd') && !$user->{"allow_$value"};
            $user->{"allow_$value"} = 1;
        } else {
            die "Duplicate NUT instant command; use advanced configuration\n"
                if grep { $_ eq $value } @{$user->{commands}};
            push @{$user->{commands}}, $value;
        }
    }
    $user->{end} = scalar @lines if $user;
    return (\@lines, \@users);
}

sub user_config {
    my ($self) = @_;
    return $self->_locked(sub {
        $self->_check_recovery();
        my ($live) = _read($self->_filename('upsd.users'));
        my $entry = $self->_pending()->{files}{'upsd.users'};
        my $content = $entry ? $entry->{content} : $live;
        my (undef, $users) = _server_users($content);
        return {
            users => [map { {
                username => $_->{username}, role => $_->{role}, allow_set => $_->{allow_set},
                allow_fsd => $_->{allow_fsd}, commands => join("\n", @{$_->{commands}}),
            } } @$users],
            digest => sha256_hex($content), staged => $entry ? 1 : 0,
            conflict => $entry && sha256_hex($live) ne $entry->{base} ? 1 : 0,
        };
    });
}

sub stage_user {
    my ($self, $digest, $username, $password, $role, $allow_set, $allow_fsd, $commands, $create) = @_;
    die "Invalid NUT username\n" unless defined($username) && $username =~ /\A[A-Za-z0-9_.-]{1,64}\z/;
    die "Invalid NUT monitor role\n" unless defined($role) && $role =~ /\A(?:none|primary|secondary)\z/;
    die "Invalid NUT user permissions\n"
        unless defined($allow_set) && "$allow_set" =~ /\A[01]\z/
            && defined($allow_fsd) && "$allow_fsd" =~ /\A[01]\z/
            && defined($create) && "$create" =~ /\A[01]\z/;
    die "Invalid NUT password\n" if defined($password) && ref($password);
    die "Invalid NUT password; whitespace, quotes, backslashes and # are not supported\n"
        if defined($password) && length($password)
            && (length($password) > 256 || $password !~ /\A[^\s#"'\\]+\z/);
    die "Invalid NUT instant commands\n" if !defined($commands) || ref($commands) || length($commands) > 8192;
    my @commands = grep { length } split /\n/, $commands, -1;
    my %seen;
    die "Invalid or duplicate NUT instant command\n"
        if grep { !/\A[A-Za-z0-9_.-]{1,128}\z/ || $seen{lc $_}++ } @commands;
    @commands = map { lc $_ } @commands;
    return $self->_locked(sub {
        $self->_check_recovery();
        my ($live) = _read($self->_filename('upsd.users'));
        my $pending = $self->_pending();
        my $entry = $pending->{files}{'upsd.users'};
        die "NUT configuration changed on disk; discard staged changes and reload\n"
            if $entry && sha256_hex($live) ne $entry->{base};
        my $old = $entry ? $entry->{content} : $live;
        die "Configuration changed; reload it before saving\n" unless defined($digest) && sha256_hex($old) eq $digest;
        my ($lines, $users) = _server_users($old);
        my ($user) = grep { $_->{username} eq $username } @$users;
        die "NUT user already exists; select it to edit\n" if $create && $user;
        die "NUT user no longer exists; reload settings\n" if !$create && !$user;
        die "A password is required for a new NUT user\n"
            if $create && (!defined($password) || $password eq '');
        if ($create) {
            pop @$lines if @$lines && $lines->[-1] eq '';
            push @$lines, '' if @$lines && $lines->[-1] ne '';
            push @$lines, "[$username]", "password = $password";
            push @$lines, "upsmon $role" if $role ne 'none';
            push @$lines, 'actions = set' if $allow_set;
            push @$lines, 'actions = fsd' if $allow_fsd;
            push @$lines, map { "instcmds = $_" } @commands;
            push @$lines, '';
        } else {
            die "A password is required for this NUT user\n"
                if (!defined($password) || $password eq '') && !@{$user->{indices}{password} // []};
            my @changes;
            my %replace = (
                upsmon => [$role ne 'none' ? ("upsmon $role") : ()],
                actions => [$allow_set ? ('actions = set') : (), $allow_fsd ? ('actions = fsd') : ()],
                instcmds => [map { "instcmds = $_" } @commands],
            );
            my %changed = (
                upsmon => $role ne $user->{role},
                actions => $allow_set != $user->{allow_set} || $allow_fsd != $user->{allow_fsd},
                instcmds => join("\n", @commands) ne join("\n", @{$user->{commands}}),
            );
            if (defined($password) && length($password)) {
                $replace{password} = ["password = $password"];
                $changed{password} = 1;
            }
            for my $key (keys %changed) {
                next unless $changed{$key};
                my @indices = @{$user->{indices}{$key} // []};
                die "Cannot replace $key with inline comments; use advanced configuration\n"
                    if grep { $lines->[$_] =~ /#/ } @indices;
                push @changes, { first => @indices ? $indices[0] : $user->{end},
                    indices => \@indices, lines => $replace{$key} };
            }
            for my $change (sort { $b->{first} <=> $a->{first} } @changes) {
                splice @$lines, $_, 1 for reverse @{$change->{indices}};
                splice @$lines, $change->{first}, 0, @{$change->{lines}};
            }
        }
        my $new = join("\n", @$lines);
        die "Configuration is too large\n" if length($new) > 1024 * 1024;
        if ($new ne $old) {
            $pending->{files}{'upsd.users'} = { base => $entry ? $entry->{base} : sha256_hex($live), content => $new };
            _save_json("$self->{state_dir}/pending.json", $pending);
        }
        return 1;
    });
}

sub stage_credential {
    my ($self, $kind, $digest, $username, $password, $role, $system, $power) = @_;
    die "Invalid NUT username\n" unless defined($username) && $username =~ /\A[A-Za-z0-9_.-]{1,64}\z/;
    die "Invalid credential type\n" unless defined($kind) && ($kind eq 'user' || $kind eq 'monitor');
    die "Invalid NUT password; whitespace, quotes, backslashes and # are not supported\n"
        if ($kind eq 'user' || (defined($password) && length($password)))
            && (!defined($password) || length($password) > 256 || $password !~ /\A[^\s#"'\\]+\z/);
    die "Invalid NUT monitor role\n" unless defined($role) && ($role eq 'primary' || $role eq 'secondary');
    if ($kind eq 'monitor') {
        require PVE::PVEMods::UPS::Config;
        die "Invalid UPS system identifier\n"
            unless PVE::PVEMods::UPS::Config::valid_monitor_system($system);
        die "Invalid UPS power value\n" unless defined($power) && $power =~ /\A\d{1,3}\z/;
    }

    return $self->_locked(sub {
        $self->_check_recovery();
        my $name = $kind eq 'user' ? 'upsd.users' : 'upsmon.conf';
        my ($live) = _read($self->_filename($name));
        my $pending = $self->_pending();
        my $entry = $pending->{files}{$name};
        die "NUT configuration changed on disk; discard staged changes and reload\n"
            if $entry && sha256_hex($live) ne $entry->{base};
        my $old = $entry ? $entry->{content} : $live;
        die "Configuration changed; reload it before saving\n"
            unless defined($digest) && $digest eq sha256_hex($old);
        my @lines = split /\n/, $old, -1;

        if ($kind eq 'user') {
            my ($start, $end);
            for my $i (0 .. $#lines) {
                if ($lines[$i] =~ /^\s*\[([^\]\s#]+)\]\s*(?:#.*)?$/) {
                    if ($1 eq $username) {
                        die "Duplicate NUT user section\n" if defined $start;
                        $start = $i;
                    } elsif (defined($start) && !defined($end)) {
                        $end = $i;
                    }
                }
            }
            if (!defined $start) {
                push @lines, '' if @lines && $lines[-1] ne '';
                push @lines, "[$username]", "password = $password", "upsmon $role", '';
            } else {
                $end //= scalar @lines;
                my ($password_line, $role_line);
                for my $i ($start + 1 .. $end - 1) {
                    if ($lines[$i] =~ /^\s*password\s*=/i) {
                        die "Duplicate or commented NUT user password directive\n"
                            if defined($password_line) || $lines[$i] =~ /#/;
                        $password_line = $i;
                    } elsif ($lines[$i] =~ /^\s*upsmon(?:\s|=)/i) {
                        die "Duplicate or commented NUT user role directive\n"
                            if defined($role_line) || $lines[$i] =~ /#/;
                        $role_line = $i;
                    }
                }
                $lines[$password_line] = "password = $password" if defined $password_line;
                $lines[$role_line] = "upsmon $role" if defined $role_line;
                my @missing;
                push @missing, "password = $password" unless defined $password_line;
                push @missing, "upsmon $role" unless defined $role_line;
                splice @lines, $end, 0, @missing if @missing;
            }
        } else {
            my @matches = grep { $lines[$_] =~ /^\s*MONITOR\s+\Q$system\E(?:\s|$)/ } 0 .. $#lines;
            die "Duplicate UPS MONITOR directives\n" if @matches > 1;
            if (@matches) {
                my $token = qr/[^\s#"'\\]+/;
                die "Unsupported MONITOR syntax; use advanced configuration\n"
                    unless $lines[$matches[0]] =~ /^([ \t]*MONITOR[ \t]+)$token[ \t]+(\d+)[ \t]+($token)[ \t]+($token)[ \t]+(primary|secondary|master|slave)([ \t]*(?:#.*)?)$/;
                my ($prefix, $previous_power, $previous_user, $previous_password, $previous_role, $suffix) = ($1, $2, $3, $4, $5, $6);
                my $new_password = defined($password) && length($password) ? $password : $previous_password;
                $previous_role = 'primary' if $previous_role eq 'master';
                $previous_role = 'secondary' if $previous_role eq 'slave';
                if ($previous_power != $power || $previous_user ne $username
                    || $previous_password ne $new_password || $previous_role ne $role) {
                    $lines[$matches[0]] = "${prefix}$system $power $username $new_password $role$suffix";
                }
            } else {
                die "A password is required for a new MONITOR entry\n" unless defined($password) && length($password);
                push @lines, '' if @lines && $lines[-1] ne '';
                push @lines, "MONITOR $system $power $username $password $role", '';
            }
        }

        my $content = join("\n", @lines);
        die "Configuration is too large\n" if length($content) > 1024 * 1024;
        if ($content ne $old) {
            $pending->{files}{$name} = { base => $entry ? $entry->{base} : sha256_hex($live), content => $content };
            _save_json("$self->{state_dir}/pending.json", $pending);
        }
        return 1;
    });
}

sub discard {
    my ($self) = @_;
    return $self->_locked(sub {
        $self->_check_recovery();
        my $path = "$self->{state_dir}/pending.json";
        unlink($path) or die "Cannot discard staged NUT configuration: $!\n" if -e $path || -l $path;
        return 1;
    });
}

sub _services {
    my ($self) = @_;
    return $self->{services}->() if $self->{services};

    print STDOUT "Checking NUT driver target state...\n";
    my $state = '';
    PVE::Tools::run_command(
        ['/usr/bin/systemctl', 'show', '--property=ActiveState', '--value', 'nut-driver.target'],
        timeout => 25,
        outfunc => sub { $state .= $_[0] },
        errfunc => sub { print STDERR "$_[0]\n"; },
    );
    if ($state eq 'active') {
        my $active_enumerators = '';
        PVE::Tools::run_command(
            ['/usr/bin/systemctl', 'list-units', '--all', '--state=active', '--plain',
             '--no-legend', '--no-pager', 'nut-driver-enumerator-daemon.service',
             'nut-driver-enumerator-daemon-activator.path', 'nut-driver-enumerator-daemon-activator.service'],
            timeout => 25,
            outfunc => sub { $active_enumerators .= "$_[0]\n" },
            errfunc => sub { print STDERR "$_[0]\n"; },
        );
        my $daemon_mode = $active_enumerators =~ /^nut-driver-enumerator-daemon(?:\.service|-activator\.(?:path|service))\s/m;
        print STDOUT $daemon_mode
            ? "Restarting the NUT driver enumerator daemon...\n"
            : "Starting NUT driver enumeration...\n";
        PVE::Tools::run_command(
            $daemon_mode
                ? ['/usr/bin/systemctl', 'restart', 'nut-driver-enumerator-daemon.service']
                : ['/usr/bin/systemctl', 'start', 'nut-driver-enumerator.service'],
            timeout => 25,
            outfunc => sub { print STDOUT "$_[0]\n"; },
            errfunc => sub { print STDERR "$_[0]\n"; },
        );
        print STDOUT "NUT driver enumeration request completed.\n";
    } elsif ($state ne 'inactive' && $state ne 'failed') {
        die "Cannot determine NUT driver target state\n";
    } else {
        print STDOUT "NUT driver target is $state; skipping driver enumeration.\n";
    }
    for my $service (qw(nut-server.service nut-monitor.service)) {
        print STDOUT "Requesting restart of $service if it is active...\n";
        PVE::Tools::run_command(
            ['/usr/bin/systemctl', 'try-restart', $service],
            timeout => 25,
            outfunc => sub { print STDOUT "$_[0]\n"; },
            errfunc => sub { print STDERR "$_[0]\n"; },
        );
        print STDOUT "Restart request for $service completed; inactive services are not started.\n";
    }
}

sub _assert_no_xattrs {
    my ($path) = @_;
    my $has_attributes = 0;
    PVE::Tools::run_command(
        ['/usr/bin/getfattr', '--no-dereference', '--absolute-names', '-m', '-', $path],
        timeout => 10,
        outfunc => sub { $has_attributes = 1 if $_[0] !~ /^\s*(?:#|$)/ },
        errfunc => sub { },
    );
    die "Cannot safely replace $path: extended attributes or ACLs are present\n" if $has_attributes;
}

sub _restore {
    my ($self, $journal) = @_;
    for my $name (sort keys %{$journal->{files}}) {
        my $entry = $journal->{files}{$name};
        my $path = $self->_filename($name);
        my ($current) = _read($path);
        _assert_no_xattrs($path);
        my $hash = sha256_hex($current);
        die "Cannot restore $name: it was changed outside this operation\n"
            unless $hash eq $entry->{before_hash} || $hash eq $entry->{after_hash};
    }
    for my $name (sort keys %{$journal->{files}}) {
        my $entry = $journal->{files}{$name};
        my $path = $self->_filename($name);
        my ($current) = _read($path);
        next if sha256_hex($current) eq $entry->{before_hash};
        _atomic($path, $entry->{content}, $entry->{metadata});
    }
}

sub _systemctl {
    my ($self, @args) = @_;
    return $self->{systemctl}->(@args) if $self->{systemctl};
    my @output;
    PVE::Tools::run_command(
        ['/usr/bin/systemctl', @args],
        timeout => 60,
        outfunc => sub { push @output, $_[0] },
        errfunc => sub { },
    );
    return join("\n", @output);
}

my %service_units = map { $_ => 1 } qw(nut.target nut-driver.target nut-server.service nut-monitor.service);

sub service_status {
    my ($self) = @_;
    my @units;
    for my $unit (qw(nut.target nut-driver.target nut-server.service nut-monitor.service)) {
        my $load = $self->_systemctl('show', '--property=LoadState', '--value', $unit);
        die "NUT service $unit is unavailable ($load)\n" unless $load eq 'loaded' || $load eq 'masked';
        push @units, {
            unit => $unit,
            active => $self->_systemctl('show', '--property=ActiveState', '--value', $unit),
            enabled => $self->_systemctl('show', '--property=UnitFileState', '--value', $unit),
        };
    }
    return { units => \@units };
}

sub service_action {
    my ($self, $unit, $action, $confirm) = @_;
    die "Unsupported NUT service\n" unless defined($unit) && $service_units{$unit};
    die "Unsupported NUT service action\n" unless defined($action) && ($action eq 'start' || $action eq 'stop');
    die "Changing NUT service state requires confirmation\n" unless $confirm;
    return $self->_locked(sub {
        $self->_check_recovery();
        my $pending = $self->_pending();
        die "Apply or discard staged NUT changes before changing services\n" if keys %{$pending->{files}};
        my $load = $self->_systemctl('show', '--property=LoadState', '--value', $unit);
        die "NUT service $unit is unavailable ($load)\n" unless $load eq 'loaded' || $load eq 'masked';
        die "NUT service $unit is masked; use advanced system administration to unmask it\n"
            if $action eq 'start' && $load eq 'masked';
        $self->_systemctl($action, $unit);
        my $active = $self->_systemctl('show', '--property=ActiveState', '--value', $unit);
        die "NUT service $unit did not reach the requested state ($active)\n"
            unless $action eq 'start' ? $active eq 'active' : ($active eq 'inactive' || $active eq 'failed');
        return 1;
    });
}

sub _setup_restore_services {
    my ($self, $setup) = @_;
    my $units = $setup->{units};
    for my $unit (qw(nut-monitor.service nut-server.service nut-driver.target)) {
        $self->_systemctl('stop', $unit) if $units->{$unit}{active} ne 'active';
    }
    $self->_systemctl('stop', 'nut.target') if $units->{'nut.target'}{active} ne 'active';
    # Re-enumeration removes driver units created by the failed configuration.
    $self->_systemctl('start', 'nut-driver-enumerator.service');
    $self->_systemctl('stop', 'nut-server.service') if $units->{'nut-server.service'}{active} ne 'active';
    $self->_systemctl('stop', 'nut-driver.target') if $units->{'nut-driver.target'}{active} ne 'active';

    for my $unit (qw(nut-monitor.service nut-server.service nut-driver-enumerator.service nut.target)) {
        my $was = $units->{$unit}{enabled};
        my $now = $self->_systemctl('show', '--property=UnitFileState', '--value', $unit);
        $self->_systemctl('unmask', $unit) if $now eq 'masked' && $was ne 'masked';
        $self->_systemctl('mask', $unit) if $now ne 'masked' && $was eq 'masked';
        $self->_systemctl('disable', $unit) if $was eq 'disabled';
        $self->_systemctl('enable', $unit) if $was eq 'enabled';
    }
}

sub _restore_policy_service {
    my ($self, $previous) = @_;
    my $unit = 'nut-monitor.service';
    $self->_systemctl('stop', $unit) if $previous->{active} ne 'active';
    my $now = $self->_systemctl('show', '--property=UnitFileState', '--value', $unit);
    $self->_systemctl('unmask', $unit) if $now eq 'masked' && $previous->{enabled} ne 'masked';
    $self->_systemctl('mask', $unit) if $now ne 'masked' && $previous->{enabled} eq 'masked';
    $self->_systemctl('enable', $unit) if $previous->{enabled} eq 'enabled';
    $self->_systemctl('disable', $unit) if $previous->{enabled} eq 'disabled';
    $self->_systemctl('start', $unit) if $previous->{active} eq 'active';
}

sub recover {
    my ($self) = @_;
    return $self->_locked(sub {
        my $path = "$self->{state_dir}/recovery.json";
        my $journal = _load_json($path) // die "No UPS recovery data exists\n";
        $self->_restore($journal);
        if ($journal->{setup}) {
            $self->_setup_restore_services($journal->{setup});
            my $guided = "$self->{state_dir}/guided.json";
            unlink($guided) or die "Cannot remove guided setup state: $!\n" if -e $guided || -l $guided;
        } elsif ($journal->{policy}) {
            $self->_restore_policy_service($journal->{policy});
        } else {
            $self->_services();
        }
        unlink($path) or die "Cannot remove UPS recovery data: $!\n";
        return 1;
    });
}

sub _validate {
    my ($pending) = @_;
    if (my $entry = $pending->{files}{'ups.conf'}) {
        require PVE::PVEMods::UPS::Config;
        my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($entry->{content});
        for my $device (@$devices) {
            die "Every UPS section requires a driver and port\n"
                unless defined($device->{driver}) && length($device->{driver})
                    && defined($device->{port}) && length($device->{port});
        }
    }
    if (my $entry = $pending->{files}{'nut.conf'}) {
        my @modes;
        for my $line (split /\n/, $entry->{content}) {
            next unless $line =~ /^\s*MODE\b/;
            die "Invalid NUT MODE directive\n"
                unless $line =~ /^[ \t]*MODE[ \t]*=[ \t]*(?:"(none|standalone|netserver|netclient)"|'(none|standalone|netserver|netclient)'|(none|standalone|netserver|netclient))[ \t]*(?:#.*)?$/;
            push @modes, 1;
        }
        die "NUT configuration requires exactly one MODE directive\n" unless @modes == 1;
    }
}

sub apply {
    my ($self, $acknowledge, $version_ack, $version_digest, $version_unknown) = @_;
    die "Applying NUT changes requires explicit confirmation\n" unless $acknowledge;
    my $version = $self->version_check();
    die "NUT version is untested or unavailable; confirm the version warning before applying\n"
        unless $version->{tested} || ($version_ack && ($version_unknown
            || (defined($version_digest) && $version_digest eq $version->{digest})));
    return $self->_locked(sub {
        $self->_check_recovery();
        my $pending = $self->_pending();
        my @names = sort keys %{$pending->{files}};
        die "No staged NUT configuration changes\n" unless @names;
        print STDOUT "Untested or unavailable NUT version warning acknowledged.\n" unless $version->{tested};
        print STDOUT "Checking staged NUT configuration...\n";
        _validate($pending);

        my $journal = { files => {} };
        for my $name (@names) {
            my $entry = $pending->{files}{$name};
            my $path = $self->_filename($name);
            my ($live, $metadata) = _read($path);
            _assert_no_xattrs($path);
            die "NUT configuration changed on disk; discard staged changes and reload\n"
                if sha256_hex($live) ne $entry->{base};
            $journal->{files}{$name} = {
                content => $live,
                metadata => $metadata,
                before_hash => sha256_hex($live),
                after_hash => sha256_hex($entry->{content}),
            };
        }

        my $recovery = "$self->{state_dir}/recovery.json";
        _save_json($recovery, $journal);
        my $ok = eval {
            for my $name (@names) {
                my $entry = $pending->{files}{$name};
                my ($current) = _read($self->_filename($name));
                die "NUT configuration changed during apply\n" if sha256_hex($current) ne $entry->{base};
                print STDOUT "Applying $name...\n";
                _atomic($self->_filename($name), $entry->{content}, $journal->{files}{$name}{metadata});
            }
            print STDOUT "Updating NUT services...\n";
            $self->_services();
            1;
        };
        my $error = $@;
        if (!$ok) {
            print STDOUT "Apply failed; restoring the previous configuration and updating NUT services...\n";
            my $restored = eval { $self->_restore($journal); $self->_services(); 1 };
            my $restore_error = $@;
            if ($restored) {
                unlink($recovery) or die "Apply failed and recovery data could not be removed: $!\n";
                die "NUT apply failed; previous configuration was restored. $error";
            }
            die "NUT apply and automatic recovery failed; recovery data was retained. $error $restore_error";
        }

        unlink($recovery) or die "NUT applied but recovery data could not be removed: $!\n";
        unlink("$self->{state_dir}/pending.json") or die "NUT applied but staged data could not be removed: $!\n";
        print STDOUT "NUT configuration applied successfully. Service update requests completed.\n";
        return 1;
    });
}

1;
