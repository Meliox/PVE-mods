package PVE::PVEMods::UpsStatus;

use strict;
use warnings;
use Exporter 'import';
use JSON::PP ();
use PVE::Tools ();
use Socket qw(AF_INET AF_INET6 inet_pton);
use Time::HiRes ();

our @EXPORT_OK = qw(get_local_ups get_ups);

my %usb_drivers = map { $_ => 1 } qw(
    usbhid-ups blazer_usb tripplite_usb bcmxcp_usb richcomm_usb nutdrv_qx
    nutdrv_atcl_usb powervar_cx_usb riello_usb
);
my %serial_drivers = map { $_ => 1 } qw(
    apcsmart apcsmart-old belkin bestfcom bestfortress bestuferrups
    bestups blazer_ser bcmxcp everups gamatronic genericups
    liebert liebert-esp2 masterguard metasys mge-shut microdowell
    nutdrv_hashx nutdrv_qx oneac optiups powercom powerpanel safenet solis tripplite
);
my @fields = qw(
    device.mfr device.model device.serial ups.mfr ups.model ups.serial
    ups.status ups.alarm ups.load ups.realpower ups.realpower.nominal
    ups.temperature battery.charge battery.runtime battery.voltage
    battery.voltage.nominal battery.temperature input.voltage output.voltage
);

sub _upsc {
    my (@args) = @_;
    my @lines;
    my $size = 0;
    PVE::Tools::run_command(
        ['/usr/bin/upsc', @args],
        timeout => 5,
        outfunc => sub {
            my ($line) = @_;
            $size += length($line);
            die "NUT output exceeds the size limit\n" if $size > 1024 * 1024;
            push @lines, $line;
        },
        errfunc => sub { },
    );
    return join("\n", @lines);
}

sub _parse_values {
    my ($output) = @_;
    my %values;
    for my $line (split /\n/, $output) {
        next unless $line =~ /^([a-zA-Z0-9._-]+):\s*(.*)$/;
        $values{$1} = $2;
    }
    return \%values;
}

sub _is_local {
    my ($values) = @_;
    my $driver = $values->{'driver.name'} // '';
    my $port = $values->{'driver.parameter.port'} // '';
    return 1 if $usb_drivers{$driver} && $port eq 'auto';
    return 1 if $serial_drivers{$driver} && $port =~ m{^/dev/[^[:space:]]+$};
    return 0;
}

sub _local_listeners {
    my $interfaces = '';
    PVE::Tools::run_command(
        ['/usr/sbin/ip', '-j', 'address', 'show'],
        timeout => 5,
        outfunc => sub { $interfaces .= $_[0] },
        errfunc => sub { },
    );
    my $decoded = JSON::PP->new->decode($interfaces);
    die "Invalid local network interface list\n" unless ref($decoded) eq 'ARRAY';
    my %local;
    for my $interface (@$decoded) {
        next unless ref($interface) eq 'HASH' && ref($interface->{addr_info}) eq 'ARRAY';
        for my $address (@{$interface->{addr_info}}) {
            next unless ref($address) eq 'HASH' && defined($address->{local});
            $local{$address->{local}} = 1;
        }
    }

    my @hosts;
    my %seen;
    PVE::Tools::run_command(
        ['/usr/bin/ss', '-H', '-ltn', 'sport = :3493'],
        timeout => 5,
        outfunc => sub {
            my @columns = split ' ', $_[0];
            my $endpoint = $columns[3] // '';
            return unless $endpoint =~ /^\[?([0-9a-fA-F:.]+)\]?:3493$/;
            my $address = $1;
            $address = '::1' if $address eq '::';
            return unless $local{$address};
            return if $address eq '127.0.0.1' || $seen{$address}++;
            my $host = inet_pton(AF_INET, $address) ? $address
                : inet_pton(AF_INET6, $address) ? "[$address]" : undef;
            push @hosts, $host if defined($host) && @hosts < 4;
        },
        errfunc => sub { },
    );
    return @hosts;
}

sub get_ups {
    require PVE::PVEMods::UPS::Manager;
    my ($nut) = PVE::PVEMods::UPS::Manager::_read('/etc/nut/nut.conf');
    my @modes = $nut =~ /^[ \t]*MODE[ \t]*=[ \t]*(?:"(none|standalone|netserver|netclient)"|'(none|standalone|netserver|netclient)'|(none|standalone|netserver|netclient))[ \t]*(?:#.*)?$/gm;
    @modes = grep { defined } @modes;
    die "Cannot determine the NUT mode from nut.conf\n"
        unless @modes == 1 && (() = $nut =~ /^\s*MODE\b/gm) == 1;
    return get_local_ups(undef, undef, undef, sub {
        require PVE::PVEMods::UPS::Config;
        my ($content) = PVE::PVEMods::UPS::Manager::_read('/etc/nut/ups.conf');
        my $devices = PVE::PVEMods::UPS::Config::parse_ups_conf($content);
        die "Too many configured UPS devices\n" if @$devices > 64;
        return [grep {
            $_->{name} =~ /\A[A-Za-z0-9._-]{1,64}\z/ &&
                _is_local({ 'driver.name' => $_->{driver}, 'driver.parameter.port' => $_->{port} })
        } @$devices];
    }) unless $modes[0] eq 'netclient';
    my ($monitor) = PVE::PVEMods::UPS::Manager::_read('/etc/nut/upsmon.conf');
    return _monitored_ups($monitor);
}

sub _monitored_ups {
    my ($content, $run, $clock) = @_;
    $run //= \&_upsc;
    $clock //= \&Time::HiRes::time;
    require PVE::PVEMods::UPS::Config;
    my (@systems, @errors, %seen);
    for my $line (split /\n/, $content) {
        next unless $line =~ /^[ \t]*MONITOR\b/;
        my ($system) = $line =~ /^[ \t]*MONITOR[ \t]+([^\s#]+)[ \t]+/;
        if (!PVE::PVEMods::UPS::Config::valid_monitor_system($system)) {
            push @errors, 'A monitor entry has an unsupported UPS address and was skipped.';
            next;
        }
        next if $seen{$system}++;
        push @systems, $system;
        die "Too many monitored UPS devices\n" if @systems > 64;
    }
    my @devices;
    my $deadline = $clock->() + 15;
    for my $system (@systems) {
        if ($clock->() >= $deadline) {
            push @errors, 'Remaining UPS devices were not queried because status collection timed out.'
                unless grep { /status collection timed out/ } @errors;
            push @devices, { name => $system, driver => '', values => {}, available => 0 };
            next;
        }
        my $output;
        if (!eval { $output = $run->($system); 1 } || !defined($output) || ref($output)) {
            push @errors, "Could not query monitored UPS '$system'.";
            push @devices, { name => $system, driver => '', values => {}, available => 0 };
            next;
        }
        my $values = _parse_values($output);
        my %reported = map { exists($values->{$_}) ? ($_ => $values->{$_}) : () } @fields;
        push @devices, { name => $system, driver => $values->{'driver.name'} // '', values => \%reported };
    }
    return { devices => \@devices, errors => \@errors };
}

sub get_local_ups {
    my ($run, $clock, $listeners, $configured) = @_;
    $run //= \&_upsc;
    $clock //= \&Time::HiRes::time;
    $listeners //= \&_local_listeners;

    my ($list, $host, $listener_error);
    if (eval { $list = $run->('-l', '127.0.0.1'); 1 }) {
        $host = '127.0.0.1';
    } else {
        my @hosts = eval { $listeners->() };
        $listener_error = 'Unable to discover local NUT listeners.' if $@;
        for my $candidate (@hosts) {
            if (eval { $list = $run->('-l', $candidate); 1 }) {
                $host = $candidate;
                last;
            }
        }
    }
    my $list_error = 'Unable to list UPS devices from the local NUT server; check that nut-client and the local NUT server are available.';
    if (!defined $host) {
        die "$list_error\n" unless $configured;
        my $devices = $configured->();
        return {
            devices => [map { { name => $_->{name}, driver => $_->{driver}, values => {}, available => 0 } } @$devices],
            errors => [$list_error, (defined($listener_error) ? $listener_error : ())],
        };
    }
    die "Invalid response from local NUT server\n" if !defined($list) || ref($list);

    my @names = grep { length } map { s/^\s+|\s+$//gr } split /\n/, $list;
    die "Too many UPS devices returned by the local NUT server\n" if @names > 64;

    my (@devices, @errors, %unavailable);
    my %seen;
    my $deadline = $clock->() + 15;
    for my $name (@names) {
        if ($name !~ /^[A-Za-z0-9._-]+$/ || $seen{$name}++) {
            push @errors, 'A UPS with an invalid or duplicate name was skipped.';
            next;
        }
        if ($clock->() >= $deadline) {
            push @errors, 'Remaining UPS devices were not queried because status collection timed out.'
                unless grep { /status collection timed out/ } @errors;
            $unavailable{$name} = 1;
            next;
        }

        my $output;
        if (!eval { $output = $run->("$name\@$host"); 1 }) {
            push @errors, "Could not query UPS '$name'; its connection type could not be verified.";
            $unavailable{$name} = 1;
            next;
        }
        if (!defined($output) || ref($output)) {
            push @errors, "Invalid response for UPS '$name'.";
            $unavailable{$name} = 1;
            next;
        }

        my $values = _parse_values($output);
        if (!_is_local($values)) {
            my $driver = $values->{'driver.name'} // '';
            if ($driver !~ /^(?:snmp-ups|netxml-ups|apcupsd-ups|dummy-ups|clone|clone-outlet|failover)$/) {
                push @errors, "Could not verify a local USB or serial connection for UPS '$name'.";
            }
            next;
        }
        my %reported = map { exists($values->{$_}) ? ($_ => $values->{$_}) : () } @fields;
        push @devices, { name => $name, driver => $values->{'driver.name'}, values => \%reported };
    }

    if ($configured) {
        my $configured_devices = eval { $configured->() };
        if ($@ || ref($configured_devices) ne 'ARRAY') {
            push @errors, 'Unable to read local UPS configuration; unavailable devices may be missing.';
        } else {
            for my $device (@$configured_devices) {
                my $name = $device->{name};
                next if $seen{$name} && !$unavailable{$name};
                push @errors, "Configured UPS '$name' was not listed by the local NUT server." unless $seen{$name};
                push @devices, { name => $name, driver => $device->{driver}, values => {}, available => 0 };
            }
        }
    }

    return { devices => \@devices, errors => \@errors };
}

1;
