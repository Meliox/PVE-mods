use strict;
use warnings;
use Test::More;
use FindBin;

my $source = "$FindBin::Bin/../../../src/modules/ups/files";
require "$source/UpsConfig.pm";
$INC{'PVE/PVEMods/UPS/Config.pm'} = "$source/UpsConfig.pm";
require "$source/UpsStatus.pm";

my %responses = (
    '-l 127.0.0.1' => "rack\nserial\nremote\nbroken\nunknown\n",
    'rack@127.0.0.1' => <<'UPS',
driver.name: usbhid-ups
driver.parameter.port: auto
driver.parameter.password: do-not-expose
device.model: Test UPS
ups.status: OL
battery.charge: 0
UPS
    'serial@127.0.0.1' => <<'UPS',
driver.name: blazer_ser
driver.parameter.port: /dev/ttyS0
ups.model: Serial UPS
UPS
    'remote@127.0.0.1' => <<'UPS',
driver.name: snmp-ups
driver.parameter.port: example.invalid
ups.model: Remote UPS
UPS
    'unknown@127.0.0.1' => "driver.name: unfamiliar\n",
);
my @commands;
my $run = sub {
    my $command = join(' ', @_);
    push @commands, $command;
    die "connection failed\n" if $command eq 'broken@127.0.0.1';
    die "unexpected command\n" unless exists $responses{$command};
    return $responses{$command};
};

my $result = PVE::PVEMods::UpsStatus::get_local_ups($run);
is_deeply(
    $result->{devices},
    [
        { name => 'rack', driver => 'usbhid-ups',
          values => { 'device.model' => 'Test UPS', 'ups.status' => 'OL', 'battery.charge' => '0' } },
        { name => 'serial', driver => 'blazer_ser', values => { 'ups.model' => 'Serial UPS' } },
    ],
    'returns local USB and serial UPS data but not remote devices or driver secrets',
);
is(scalar @{$result->{errors}}, 2, 'reports failed queries and unverifiable connections');
is($commands[0], '-l 127.0.0.1', 'lists only the local server');

my @invalid_commands;
my $invalid = PVE::PVEMods::UpsStatus::get_local_ups(sub {
    push @invalid_commands, [@_];
    return "bad name\nbad\@remote\n" if $_[0] eq '-l';
    die 'unexpected lookup';
});
is(scalar @invalid_commands, 1, 'does not invoke upsc for invalid device names');
is(scalar @{$invalid->{errors}}, 2, 'reports rejected names');

my $ok = eval {
    PVE::PVEMods::UpsStatus::get_local_ups(sub { die "local server unavailable\n" }, undef, sub { return () });
    1;
};
ok(!$ok, 'local server failure is not treated as an empty list');
like($@, qr/Unable to list UPS devices/, 'local server failure is surfaced');

my @times = (0, 0, 15);
my $timed = PVE::PVEMods::UpsStatus::get_local_ups(sub {
    return "one\ntwo\n" if $_[0] eq '-l';
    return "driver.name: usbhid-ups\ndriver.parameter.port: auto\n";
}, sub { shift @times });
is(scalar @{$timed->{devices}}, 1, 'stops further queries when the collection budget expires');
like($timed->{errors}[0], qr/timed out/, 'reports incomplete status collection');

my @fallback_commands;
my $fallback = PVE::PVEMods::UpsStatus::get_local_ups(sub {
    my $command = join(' ', @_);
    push @fallback_commands, $command;
    die "loopback unavailable\n" if $command eq '-l 127.0.0.1';
    return "rack\n" if $command eq '-l 192.0.2.10';
    return "driver.name: usbhid-ups\ndriver.parameter.port: auto\nups.status: OL\n"
        if $command eq 'rack@192.0.2.10';
    die "unexpected lookup\n";
}, undef, sub { return '192.0.2.10' });
is(scalar @{$fallback->{devices}}, 1, 'queries a local listener when loopback is unavailable');
is($fallback_commands[-1], 'rack@192.0.2.10', 'queries devices on the successful listener');

{
    my @queried;
    my $monitored = PVE::PVEMods::UpsStatus::_monitored_ups(<<'CONF', sub {
MONITOR rack@remote.example:3493 1 user secret secondary
MONITOR rack@remote.example:3493 1 user other-secret secondary
MONITOR other@[2001:db8::1]:3493 1 user password secondary
MONITOR --malformed 1 user password secondary
CONF
        push @queried, $_[0];
        die "offline\n" if $_[0] =~ /^other/;
        return "driver.name: usbhid-ups\nups.status: OL\ndriver.parameter.password: hidden\n";
    });
    is_deeply(\@queried, ['rack@remote.example:3493', 'other@[2001:db8::1]:3493'],
        'queries each valid monitored system once, including IPv6');
    is_deeply($monitored->{devices}, [{
        name => 'rack@remote.example:3493', driver => 'usbhid-ups', values => { 'ups.status' => 'OL' },
    }, {
        name => 'other@[2001:db8::1]:3493', driver => '', values => {}, available => 0,
    }], 'reports public UPS fields and retains unavailable monitored systems');
    is(scalar @{$monitored->{errors}}, 2, 'reports unsupported and unavailable monitored systems');
    unlike(join(' ', @{$monitored->{errors}}), qr/secret|password/, 'errors do not reveal monitor credentials');
}

{
    my $configured = sub { return [
        { name => 'rack', driver => 'usbhid-ups', port => 'auto' },
        { name => 'missing', driver => 'blazer_ser', port => '/dev/ttyS0' },
    ] };
    my $offline = PVE::PVEMods::UpsStatus::get_local_ups(
        sub { die "offline\n" }, undef, sub { die "listener discovery failed\n" }, $configured,
    );
    is_deeply($offline->{devices}, [
        { name => 'rack', driver => 'usbhid-ups', values => {}, available => 0 },
        { name => 'missing', driver => 'blazer_ser', values => {}, available => 0 },
    ], 'local server failure retains configured local devices without readings');
    is(scalar @{$offline->{errors}}, 2, 'reports server and listener discovery failures');
    my $partial = PVE::PVEMods::UpsStatus::get_local_ups(
        sub { return "rack\nremote\n" if $_[0] eq '-l'; die "offline\n" },
        undef, undef, $configured,
    );
    is_deeply($partial->{devices}, $offline->{devices},
        'retains failed and unlisted configured local devices, but not unverified remote devices');
    like(join(' ', @{$partial->{errors}}), qr/Configured UPS 'missing' was not listed/,
        'reports configured devices absent from the server list');
    my $broken_config = PVE::PVEMods::UpsStatus::get_local_ups(
        sub { return "rack\n" if $_[0] eq '-l'; return "driver.name: usbhid-ups\ndriver.parameter.port: auto\nups.status: OL\n" },
        undef, undef, sub { die "bad configuration\n" },
    );
    is($broken_config->{devices}[0]{name}, 'rack', 'configuration read failure does not hide live devices');
    like($broken_config->{errors}[0], qr/Unable to read local UPS configuration/, 'reports configuration read failure');
}

{
    my @times = (0, 0, 15);
    my $timed = PVE::PVEMods::UpsStatus::_monitored_ups(
        "MONITOR one\@host 1 user secret secondary\nMONITOR two\@host 1 user secret secondary\n",
        sub { return "ups.status: OL\n" }, sub { shift @times },
    );
    is($timed->{devices}[1]{name}, 'two@host', 'retains monitored devices not queried before the deadline');
    is($timed->{devices}[1]{available}, 0, 'marks timed-out devices unavailable');
}

{
    no warnings qw(redefine once);
    local $INC{'PVE/PVEMods/UPS/Manager.pm'} = __FILE__;
    local *PVE::PVEMods::UPS::Manager::_read = sub {
        return "MODE=netclient\n" if $_[0] eq '/etc/nut/nut.conf';
        return "MONITOR rack\@server 1 user secret secondary\n" if $_[0] eq '/etc/nut/upsmon.conf';
        die "unexpected read";
    };
    local *PVE::PVEMods::UpsStatus::_upsc = sub {
        is($_[0], 'rack@server', 'client status queries the live monitor address');
        return "ups.status: OL\n";
    };
    my $status = PVE::PVEMods::UpsStatus::get_ups();
    is($status->{devices}[0]{name}, 'rack@server', 'client mode returns monitored remote UPS status');
}

{
    no warnings qw(redefine once);
    local $INC{'PVE/PVEMods/UPS/Manager.pm'} = __FILE__;
    local *PVE::PVEMods::UPS::Manager::_read = sub {
        return "MODE=standalone\n" if $_[0] eq '/etc/nut/nut.conf';
        return "[local]\ndriver=usbhid-ups\nport=auto\n[remote]\ndriver=snmp-ups\nport=example\n"
            if $_[0] eq '/etc/nut/ups.conf';
        die "unexpected read";
    };
    local *PVE::PVEMods::UpsStatus::_upsc = sub { die "offline\n" };
    local *PVE::PVEMods::UpsStatus::_local_listeners = sub { return () };
    my $status = PVE::PVEMods::UpsStatus::get_ups();
    is_deeply($status->{devices}, [
        { name => 'local', driver => 'usbhid-ups', values => {}, available => 0 },
    ], 'local fallback excludes configured network drivers');
}

{
    no warnings qw(redefine once);
    local *PVE::Tools::run_command = sub {
        my ($command, %options) = @_;
        if ($command->[0] eq '/usr/sbin/ip') {
            $options{outfunc}->('[{"addr_info":[{"local":"192.0.2.10"},{"local":"::1"}]}]');
        } else {
            $options{outfunc}->('LISTEN 0 16 192.0.2.10:3493 0.0.0.0:*');
            $options{outfunc}->('LISTEN 0 16 192.0.2.99:3493 0.0.0.0:*');
            $options{outfunc}->('LISTEN 0 16 [::]:3493 [::]:*');
        }
    };
    is_deeply([PVE::PVEMods::UpsStatus::_local_listeners()], ['192.0.2.10', '[::1]'],
        'only discovers listeners on locally assigned addresses');
}

done_testing();
