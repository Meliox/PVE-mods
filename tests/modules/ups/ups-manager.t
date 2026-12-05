use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use Fcntl qw(:DEFAULT :flock);
use POSIX ();
use Symbol qw(gensym);
use JSON::PP qw(encode_json);
use Errno qw(EOPNOTSUPP);
use PVE::Syscall qw(getxattr setxattr);

my $source = "$FindBin::Bin/../../../src/modules/ups/files";
require "$source/UpsEdit.pm";
$INC{'PVE/PVEMods/UPS/Edit.pm'} = "$source/UpsEdit.pm";
require "$source/UpsConfig.pm";
$INC{'PVE/PVEMods/UPS/Config.pm'} = "$source/UpsConfig.pm";
require "$source/UpsManager.pm";

my %version_output = (
    '/usr/bin/upsc' => 'Network UPS Tools upsc 2.8.4 release',
    '/usr/sbin/upsd' => 'Network UPS Tools upsd 2.8.4 release',
);
{
    no warnings qw(redefine once);
    my $run_command = \&PVE::Tools::run_command;
    *PVE::Tools::run_command = sub {
        my ($command, %opts) = @_;
        if (@$command == 2 && $command->[1] eq '-V' && exists $version_output{$command->[0]}) {
            my $output = $version_output{$command->[0]};
            die "version command failed\n" unless defined $output;
            $opts{outfunc}->($output);
            return;
        }
        return $run_command->(@_);
    };
}

my $tmp = tempdir(CLEANUP => 1);
my $config = "$tmp/nut";
my $state = "$tmp/state";
mkdir $config or die $!;
my $path = "$config/ups.conf";
open my $fh, '>', $path or die $!;
print {$fh} "[rack]\ndriver = usbhid-ups\nport = auto\npassword = secret-value\n";
close $fh;
chmod 0640, $path;
my $manager = PVE::PVEMods::UPS::Manager->new(config_dir => $config, state_dir => $state);
{
    $manager->read_config('ups.conf');
    pipe(my $reader, my $writer) or die $!;
    my $pid = fork();
    die "fork failed: $!" unless defined $pid;
    if (!$pid) {
        close $reader;
        sysopen(my $lock, "$state/lock", O_RDWR) or POSIX::_exit(1);
        flock($lock, LOCK_EX) or POSIX::_exit(1);
        syswrite($writer, "ready\n");
        select(undef, undef, undef, 0.3);
        close $lock;
        POSIX::_exit(0);
    }
    close $writer;
    is(scalar <$reader>, "ready\n", 'another operation acquired the UPS lock');
    my $locked_view = $manager->read_config('ups.conf');
    ok(defined($locked_view->{digest}), 'a concurrent read waits for a short operation instead of failing');
    close $reader;
    waitpid($pid, 0);
    is($?, 0, 'lock holder completed');
}
{
    no warnings qw(redefine once);
    sysopen(my $lock, "$state/lock", O_RDWR) or die $!;
    flock($lock, LOCK_EX) or die $!;
    my $time = 0;
    local *PVE::PVEMods::UPS::Manager::clock_gettime = sub { my $now = $time; $time += 5; return $now };
    local *PVE::PVEMods::UPS::Manager::sleep = sub { };
    ok(!eval { $manager->read_config('ups.conf'); 1 }, 'lock waiting is bounded');
    like($@, qr/still in progress; try again/, 'reports a long-running operation instead of blocking indefinitely');
    close $lock;
}
{
    no warnings qw(redefine once);
    my @commands;
    local *PVE::Tools::run_command = sub {
        my ($command, %opts) = @_;
        push @commands, $command;
        $opts{outfunc}->($command->[0] eq '/usr/bin/upsc'
            ? 'Network UPS Tools upsc 2.8.4 release' : 'Network UPS Tools upsd 2.8.3 release');
    };
    is_deeply($manager->version_info(), {
        client => 'Network UPS Tools upsc 2.8.4 release', server => 'Network UPS Tools upsd 2.8.3 release',
    }, 'reports the installed NUT client and server versions separately');
    is_deeply(\@commands, [['/usr/bin/upsc', '-V'], ['/usr/sbin/upsd', '-V']],
        'version queries do not interact with NUT services');
    local *PVE::Tools::run_command = sub { die "version command failed\n"; };
    ok(!eval { $manager->version_info(); 1 }, 'reports errors from version commands');
}
my $view = $manager->read_config('ups.conf');
unlike($view->{text}, qr/secret-value/, 'configuration response masks credentials');
my $changed = $view->{text};
$changed =~ s/port = auto/port = \/dev\/ttyS0/;
$manager->stage_config('ups.conf', $changed, $view->{digest}, 0);
open $fh, '<', $path or die $!;
my $live = do { local $/; <$fh> };
close $fh;
like($live, qr/port = auto/, 'staging does not change live NUT configuration');
my $staged = $manager->read_config('ups.conf');
ok($staged->{staged}, 'reports staged changes');
like($staged->{text}, qr/port = \/dev\/ttyS0/, 'returns staged settings');
is((stat("$state/pending.json"))[2] & 0777, 0600, 'protects staged credentials');
ok(!eval { $manager->stage_config('ups.conf', $view->{text}, $view->{digest}, 0); 1 },
    'rejects a stale editor digest');
open $fh, '>>', $path or die $!;
print {$fh} "# external edit\n";
close $fh;
ok($manager->read_config('ups.conf')->{conflict}, 'reports changes made outside the editor');
ok(!eval { $manager->stage_config('ups.conf', $staged->{text}, $staged->{digest}, 0); 1 },
    'refuses staging over an external edit');
$manager->discard();
ok(!$manager->read_config('ups.conf')->{staged}, 'discard removes pending changes');

my $calls = 0;
$manager->{services} = sub { $calls++; };
$view = $manager->read_config('ups.conf');
$changed = $view->{text};
$changed =~ s/port = auto/port = \/dev\/ttyS0/;
$manager->stage_config('ups.conf', $changed, $view->{digest}, 0);
ok(!eval { $manager->apply(0); 1 }, 'apply requires explicit confirmation');
$manager->apply(1);
open $fh, '<', $path or die $!;
$live = do { local $/; <$fh> };
close $fh;
like($live, qr/port = \/dev\/ttyS0/, 'confirmed apply writes staged configuration');
like($live, qr/password = secret-value/, 'apply preserves hidden credentials');
is((stat($path))[2] & 0777, 0640, 'apply preserves file permissions');
is($calls, 1, 'applies NUT service changes');
ok(!-e "$state/pending.json" && !-e "$state/recovery.json", 'clears staged and recovery data after success');

$view = $manager->read_config('ups.conf');
$changed = $view->{text};
$changed =~ s/port = \/dev\/ttyS0/port = auto/;
$manager->stage_config('ups.conf', $changed, $view->{digest}, 0);
$calls = 0;
$manager->{services} = sub { die "simulated service failure\n" if ++$calls == 1 };
ok(!eval { $manager->apply(1); 1 }, 'service failure is reported');
like($@, qr/not rolled back.*simulated service failure/s, 'reports partial apply and the original service error');
open $fh, '<', $path or die $!;
$live = do { local $/; <$fh> };
close $fh;
like($live, qr/port = auto/, 'service failure does not roll back applied configuration');
is($calls, 1, 'does not retry service changes as a rollback');
ok(-e "$state/pending.json" && !-e "$state/recovery.json", 'retains staged edits without creating recovery data');
ok($manager->read_config('ups.conf')->{conflict}, 'reports that the live file changed during the failed apply');
$manager->discard();

open $fh, '>', "$state/recovery.json" or die $!;
print {$fh} "{}\n";
close $fh;
ok(!eval { $manager->read_config('ups.conf'); 1 }, 'blocks edits while legacy recovery data exists');
like($@, qr/Legacy UPS recovery data.*manually/s, 'requests manual review of legacy recovery data');
ok(!eval { $manager->discard(); 1 }, 'discard cannot remove legacy recovery data');
ok(-e "$state/recovery.json", 'preserves legacy recovery data for manual review');
unlink("$state/recovery.json") or die $!;
$manager->{services} = sub { };
ok(!$manager->read_config('ups.conf')->{staged}, 'configuration is accessible after legacy recovery data is removed');

for my $fixture (
    ['upsd.users', "[monitor]\npassword = old-secret\nupsmon secondary\ninstcmds = all\n"],
    ['upsmon.conf', "MONITOR rack\@localhost 1 monitor old-secret secondary\nMONITOR remote\@other 1 other remote-secret secondary\n"],
) {
    open $fh, '>', "$config/$fixture->[0]" or die $!;
    print {$fh} $fixture->[1];
    close $fh;
}
my $user_view = $manager->read_config('upsd.users');
$manager->stage_credential('user', $user_view->{digest}, 'monitor', 'new-secret', 'primary');
my $monitor_view = $manager->read_config('upsmon.conf');
$manager->stage_credential('monitor', $monitor_view->{digest}, 'monitor', 'new-secret', 'primary', 'rack@localhost', 1);
unlike($manager->read_config('upsd.users')->{text}, qr/new-secret|old-secret/, 'never returns staged passwords');
ok(!eval { $manager->stage_credential('user', $user_view->{digest}, 'monitor', 'second', 'primary'); 1 },
    'rejects stale credential updates');
ok(!eval { $manager->stage_credential('user', 'x', 'monitor', "bad\nsecret", 'primary'); 1 },
    'rejects credential directive injection');
for my $invalid ('ups@', 'ups@@host', 'ups@host:0', 'ups@host:65536', 'ups@[::::]', 'ups@host:abc') {
    ok(!eval { $manager->stage_credential('monitor', 'x', 'monitor', 'secret', 'primary', $invalid, 1); 1 },
        "rejects malformed monitor identifier $invalid");
    like($@, qr/Invalid UPS system identifier/, 'reports invalid monitor identifier before staging');
}
$manager->apply(1);
open $fh, '<', "$config/upsd.users" or die $!;
my $users = do { local $/; <$fh> };
close $fh;
like($users, qr/password = new-secret\nupsmon primary\ninstcmds = all/, 'updates user credentials and preserves other privileges');
open $fh, '<', "$config/upsmon.conf" or die $!;
my $monitors = do { local $/; <$fh> };
close $fh;
like($monitors, qr/MONITOR rack\@localhost 1 monitor new-secret primary/, 'updates the selected monitoring credential');
like($monitors, qr/MONITOR remote\@other 1 other remote-secret secondary/, 'preserves unrelated remote monitoring');

{
    no warnings qw(redefine once);
    $view = $manager->read_config('ups.conf');
    $changed = $view->{text} =~ s/port = auto/port = \/dev\/ttyS0/r;
    $manager->stage_config('ups.conf', $changed, $view->{digest}, 0);
    my $service_calls = 0;
    $manager->{services} = sub { $service_calls++ };
    my $run_command = \&PVE::Tools::run_command;
    local *PVE::Tools::run_command = sub {
        my ($command) = @_;
        die "simulated metadata copy failure\n" if $command->[0] eq '/usr/bin/cp';
        return $run_command->(@_);
    };
    ok(!eval { $manager->apply(1); 1 }, 'metadata preservation failure aborts apply');
    like($@, qr/simulated metadata copy failure/, 'reports the metadata preservation error');
    open my $in, '<', $path or die $!;
    like(do { local $/; <$in> }, qr/port = auto/, 'metadata failure leaves the live configuration unchanged');
    close $in;
    is($service_calls, 0, 'metadata failure does not update services');
    ok($manager->read_config('ups.conf')->{staged}, 'metadata failure retains staged edits');
    is_deeply([glob("$config/.pve-mods-ups-*")], [], 'metadata failure removes the temporary file');
    $manager->discard();
    $manager->{services} = sub { };
}

my $metadata_fixture = sub {
    my ($name) = @_;
    my $dir = "$tmp/metadata-$name";
    mkdir $dir or die $!;
    my $file = "$dir/ups.conf";
    open my $out, '>', $file or die $!;
    print {$out} "[rack]\ndriver = usbhid-ups\nport = auto\n";
    close $out or die $!;
    my $mgr = PVE::PVEMods::UPS::Manager->new(
        config_dir => $dir, state_dir => "$tmp/metadata-$name-state", services => sub { },
    );
    return ($mgr, $file);
};

my $read_xattr = sub {
    my ($file, $name) = @_;
    my $value = "\0" x 4096;
    my $length = syscall(getxattr, $file, $name, $value, length($value));
    die "Cannot read test attribute $name: $!\n" if $length < 0;
    return substr($value, 0, $length);
};

SKIP: {
    my ($mgr, $file) = $metadata_fixture->('xattr');
    my $name = 'user.pve_mods_test';
    my $value = 'value';
    my $result = syscall(setxattr, $file, $name, $value, length($value), 0);
    skip 'test filesystem does not support user xattrs', 2
        if $result < 0 && $! == EOPNOTSUPP;
    die "Cannot set test xattr: $!\n" if $result < 0;
    my $view = $mgr->read_config('ups.conf');
    my $changed = $view->{text} =~ s/port = auto/port = \/dev\/ttyS0/r;
    $mgr->stage_config('ups.conf', $changed, $view->{digest}, 0);
    $mgr->apply(1);
    open my $in, '<', $file or die $!;
    like(do { local $/; <$in> }, qr/port = \/dev\/ttyS0/, 'applies configuration with extended attributes');
    close $in;
    is($read_xattr->($file, $name), $value, 'atomic replacement preserves the extended attribute value');
}

SKIP: {
    my ($mgr, $file) = $metadata_fixture->('acl');
    my $name = 'system.posix_acl_access';
    # Linux POSIX ACL xattrs contain a version followed by little-endian tag/permissions/ID entries.
    my $acl = pack('V', 2) . join('', map { pack('vvV', @$_) } (
        [0x01, 6, 0xffffffff], # owner
        [0x02, 4, $>],         # named user
        [0x04, 4, 0xffffffff], # group
        [0x10, 4, 0xffffffff], # mask
        [0x20, 0, 0xffffffff], # other
    ));
    my $result = syscall(setxattr, $file, $name, $acl, length($acl), 0);
    skip 'test filesystem does not support ACLs', 2
        if $result < 0 && $! == EOPNOTSUPP;
    die "Cannot set test ACL: $!\n" if $result < 0;
    my $view = $mgr->read_config('ups.conf', 1);
    $mgr->stage_config('ups.conf', "$view->{text}\n# ACL edit\n", $view->{digest}, 0, 1);
    $mgr->apply(1);
    is($read_xattr->($file, $name), $acl, 'atomic replacement preserves the complete access ACL');
    ok(!$mgr->read_config('ups.conf')->{staged}, 'configuration with an ACL applies successfully');
}

$manager->discard();
$view = $manager->read_config('ups.conf');
$changed = $view->{text} . "\n[invalid]\nport = auto\n";
$manager->stage_config('ups.conf', $changed, $view->{digest}, 0);
$calls = 0;
$manager->{services} = sub { $calls++ };
ok(!eval { $manager->apply(1); 1 }, 'rejects a UPS section without a driver');
is($calls, 0, 'does not touch services when validation fails');
ok(!-e "$state/recovery.json", 'does not create a recovery journal before validation succeeds');
$manager->discard();

open $fh, '>>', $path or die $!;
print {$fh} "[hidden] # Existing section with a comment\n", "driver = usbhid-ups\nport = auto\n";
close $fh;
$view = $manager->read_config('ups.conf');
$changed = $view->{text} . "\n[hidden]\ndriver = usbhid-ups\nport = auto\n";
ok(!eval { $manager->stage_config('ups.conf', $changed, $view->{digest}, 0); 1 },
    'refuses a duplicate UPS section even when its existing header is hidden');
like($@, qr/Duplicate UPS section/, 'reports the duplicate before saving staged configuration');

open $fh, '>', "$config/nut.conf" or die $!;
print {$fh} "MODE=standalone\n";
close $fh;
$view = $manager->read_config('nut.conf');
$changed = $view->{text} =~ s/MODE=standalone/MODE=invalid/r;
$manager->stage_config('nut.conf', $changed, $view->{digest}, 0);
ok(!eval { $manager->apply(1); 1 }, 'rejects an invalid NUT MODE before applying');
is($calls, 0, 'invalid NUT MODE does not touch services');

{
    no warnings qw(redefine once);
    my @commands;
    my $target = 'active';
    my $units = '';
    local *PVE::Tools::run_command = sub {
        my ($command, %opts) = @_;
        push @commands, join(' ', @$command);
        $opts{outfunc}->($target) if $command->[1] eq 'show';
        $opts{outfunc}->($units) if $command->[1] eq 'list-units' && length($units);
    };
    my $service_manager = PVE::PVEMods::UPS::Manager->new(config_dir => $config, state_dir => $state);
    $service_manager->_services();
    ok(grep(/ start nut-driver-enumerator\.service$/, @commands), 'uses the one-shot enumerator normally');
    @commands = ();
    $units = 'nut-driver-enumerator-daemon.service loaded active running';
    $service_manager->_services();
    ok(grep(/ restart nut-driver-enumerator-daemon\.service$/, @commands), 'preserves an active enumerator daemon');
    ok(!grep(/ start nut-driver-enumerator\.service$/, @commands), 'does not start the conflicting one-shot enumerator');
    @commands = ();
    $units = 'nut-driver-enumerator-daemon-activator.path loaded active waiting';
    $service_manager->_services();
    ok(grep(/ restart nut-driver-enumerator-daemon\.service$/, @commands), 'preserves daemon activator mode');
    @commands = ();
    $target = 'inactive';
    $service_manager->_services();
    ok(!grep(/enumerator/, @commands), 'does not enumerate when the driver target is inactive');
    is(scalar(grep(/try-restart/, @commands)), 2, 'uses try-restart for server and monitor');
}

SKIP: {
    skip 'upsdrvctl is not installed', 2 unless -x '/usr/sbin/upsdrvctl';
    my $nutdir = "$tmp/native-nut";
    my $nativedir = "$tmp/native-state";
    mkdir $nutdir or die $!;
    mkdir $nativedir or die $!;
    open $fh, '>', "$nutdir/ups.conf" or die $!;
    print {$fh} "[native]\ndriver = usbhid-ups\nport = auto\n";
    close $fh;
    my $native = PVE::PVEMods::UPS::Manager->new(
        config_dir => $nutdir, state_dir => "$tmp/native-manager", services => sub { },
    );
    my $native_view = $native->read_config('ups.conf');
    $native->stage_config('ups.conf', $native_view->{text}, $native_view->{digest}, 0);
    $native->apply(1);
    local $ENV{NUT_CONFPATH} = $nutdir;
    local $ENV{NUT_STATEPATH} = $nativedir;
    my $stderr = gensym();
    my $pid = open3(undef, my $stdout, $stderr, '/usr/sbin/upsdrvctl', '-t', 'start', 'native');
    my $output = do { local $/; <$stdout> };
    my $diagnostics = do { local $/; <$stderr> };
    waitpid($pid, 0);
    is($?, 0, 'native upsdrvctl accepts the applied isolated UPS configuration in test mode');
    like($diagnostics, qr/exec:.*usbhid-ups.*-a native/, 'native UPS driver dry run uses the configured driver');
}

{
    my $dir = "$tmp/basic";
    mkdir $dir or die $!;
    for my $fixture (
        ['nut.conf', "MODE=\"netserver\" # existing mode\n"],
        ['ups.conf', "# global\n[first] # primary UPS\ndriver = usbhid-ups # driver comment\nport = \"auto\"\npassword = keep-secret\n[second]\ndriver = blazer_ser\nport = /dev/ttyS0\n"],
    ) {
        open my $out, '>', "$dir/$fixture->[0]" or die $!;
        print {$out} $fixture->[1];
        close $out;
    }
    my $basic = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/basic-state");
    my $settings = $basic->basic_config();
    is($settings->{mode}, 'netserver', 'basic view parses a quoted existing mode');
    is(scalar @{$settings->{devices}}, 2, 'basic view includes multiple existing UPS devices');
    ok(!eval { $basic->stage_basic('netclient', 'first', undef, undef, $settings->{nut_digest}, $settings->{ups_digest}); 1 },
        'rejects incomplete UPS settings');
    $basic->stage_basic('netserver', 'first', 'usbhid-ups', 'auto', $settings->{nut_digest}, $settings->{ups_digest});
    ok(!-e "$tmp/basic-state/pending.json", 'unchanged basic settings do not rewrite quoted values or create a staged change');
    $basic->stage_basic('standalone', 'first', 'nutdrv_qx', '/dev/ttyUSB0', $settings->{nut_digest}, $settings->{ups_digest});
    my $raw = $basic->read_config('ups.conf', 1);
    like($raw->{text}, qr/driver = nutdrv_qx # driver comment\nport = \/dev\/ttyUSB0\npassword = keep-secret/,
        'basic changes preserve comments and other directives');
    like($raw->{text}, qr/\[second\]\ndriver = blazer_ser\nport = \/dev\/ttyS0/, 'basic changes preserve other devices');
    like($basic->read_config('nut.conf', 1)->{text}, qr/MODE=standalone # existing mode/,
        'basic changes preserve the mode comment');
    ok(!eval { $basic->stage_basic('none', 'first', 'usbhid-ups', 'auto', $settings->{nut_digest}, $settings->{ups_digest}); 1 },
        'basic staging rejects stale snapshots');
    my $raw_text = $raw->{text} =~ s/password = keep-secret/password = changed-secret/r;
    $basic->stage_config('ups.conf', $raw_text, $raw->{digest}, 0, 1);
    like($basic->read_config('ups.conf', 1)->{text}, qr/password = changed-secret/, 'raw mode stages secret and unsupported directives');
    unlike($basic->read_config('ups.conf')->{text}, qr/changed-secret/, 'protected view remains redacted');
    ok(!eval { $basic->stage_config('ups.conf', $raw_text, $raw->{digest}, 0, 1); 1 },
        'raw staging rejects a stale digest');
    ok(!eval { $basic->stage_config('ups.conf', "bad\0text", $basic->read_config('ups.conf', 1)->{digest}, 0, 1); 1 },
        'raw staging rejects NUL bytes');
    open my $livefh, '<', "$dir/ups.conf" or die $!;
    my $live_text = do { local $/; <$livefh> };
    close $livefh;
    like($live_text, qr/password = keep-secret/, 'staging does not change the live file');
    open my $external, '>>', "$dir/ups.conf" or die $!;
    print {$external} "# external edit\n";
    close $external;
    ok($basic->basic_config()->{conflict}, 'basic view reports an externally changed staged file');
    my $after_external = $basic->basic_config();
    ok(!eval {
        $basic->stage_basic('standalone', 'first', 'usbhid-ups', 'auto',
            $after_external->{nut_digest}, $after_external->{ups_digest});
        1;
    }, 'basic editing refuses to overwrite an external change');
    ok(!eval {
        $basic->stage_config('ups.conf', 'replacement', $after_external->{ups_digest}, 0, 1);
        1;
    }, 'raw editing also refuses to overwrite an external change');
}

{
    my $dir = "$tmp/rename-device";
    mkdir $dir or die $!;
    my $ups = "[old]\n    driver = usbhid-ups\n    port = auto\n[other]\n    driver = usbhid-ups\n    port = auto\n";
    my $monitors = "MONITOR old 1 mon secret primary # implicit localhost\n"
        . "MONITOR old\@localhost 1 mon secret primary # keep\n"
        . "MONITOR old\@127.0.0.1:3494 1 mon secret secondary\n"
        . "MONITOR old\@[::1] 1 mon secret secondary\n"
        . "MONITOR old\@remote 1 mon secret secondary\n";
    for my $fixture (['ups.conf', $ups], ['upsmon.conf', $monitors]) {
        open my $out, '>', "$dir/$fixture->[0]" or die $!;
        print {$out} $fixture->[1];
        close $out;
    }
    my $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/rename-state");
    my $options = $mgr->option_config('device_setup', 'old');
    my %values = map { $_->{key} => $_->{value} } @{$options->{fields}};
    $values{new_name} = 'other';
    $values{monitor_digest} = $options->{monitor_digest};
    ok(!eval { $mgr->stage_options('device_setup', 'old', $options->{digest}, encode_json(\%values)); 1 },
        'rejects a duplicate UPS rename');
    $values{new_name} = 'new';
    $values{monitor_digest} = 'stale';
    ok(!eval { $mgr->stage_options('device_setup', 'old', $options->{digest}, encode_json(\%values)); 1 },
        'rejects a stale monitor snapshot during rename');
    ok(!-e "$tmp/rename-state/pending.json", 'failed renames stage neither file');
    $values{monitor_digest} = $options->{monitor_digest};
    $mgr->stage_options('device_setup', 'old', $options->{digest}, encode_json(\%values));
    my $staged_ups = $mgr->read_config('ups.conf', 1)->{text};
    my $staged_monitors = $mgr->read_config('upsmon.conf', 1)->{text};
    like($staged_ups, qr/^\[new\]$/m, 'stages the UPS section rename');
    like($staged_monitors, qr/^MONITOR new 1 mon secret primary # implicit localhost$/m,
        'updates a monitor with an implicit localhost address');
    like($staged_monitors, qr/MONITOR new\@localhost 1 mon secret primary # keep/, 'updates loopback while preserving the line');
    like($staged_monitors, qr/MONITOR new\@127\.0\.0\.1:3494/, 'updates IPv4 loopback with port');
    like($staged_monitors, qr/MONITOR new\@\[::1\]/, 'updates IPv6 loopback');
    like($staged_monitors, qr/MONITOR old\@remote/, 'does not rename a potentially remote UPS');
    open my $in, '<', "$dir/ups.conf" or die $!;
    is(do { local $/; <$in> }, $ups, 'rename leaves live UPS configuration unchanged');
    close $in;
    open $in, '<', "$dir/upsmon.conf" or die $!;
    is(do { local $/; <$in> }, $monitors, 'rename leaves live monitor configuration unchanged');
    close $in;
}

{
    my $dir = "$tmp/client-basic";
    mkdir $dir or die $!;
    for my $fixture (['nut.conf', "MODE=none\n"], ['ups.conf', "# no local devices\n"]) {
        open my $out, '>', "$dir/$fixture->[0]" or die $!;
        print {$out} $fixture->[1];
        close $out;
    }
    my $basic = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/client-basic-state");
    my $settings = $basic->basic_config();
    $basic->stage_basic('netclient', undef, undef, undef, $settings->{nut_digest}, $settings->{ups_digest});
    like($basic->read_config('nut.conf', 1)->{text}, qr/^MODE=netclient$/m,
        'stages client mode without a local UPS');
    ok(!$basic->read_config('ups.conf', 1)->{staged}, 'mode-only changes leave UPS configuration untouched');
}

{
    my $dir = "$tmp/device-setup";
    mkdir $dir or die $!;
    my $original = "# keep globals\n[existing]\ndriver = usbhid-ups # driver note\nport = auto # port note\n"
        . "onlinedischarge_calibration = 1\nlbrb_log_delay_without_calibrating = 1\n"
        . "override.battery.type = \"old type\" # preserve note\nsecret = untouched\n"
        . "override.device.model = old\n"
        . "override.battery.charge.low = 50\n";
    for my $fixture (['nut.conf', "MODE=standalone\n"], ['ups.conf', $original],
        ['upsmon.conf', "MONITOR existing\@localhost 1 mon secret primary\nMONITOR existing\@other 1 mon secret secondary\n"]) {
        open my $out, '>', "$dir/$fixture->[0]" or die $!;
        print {$out} $fixture->[1];
        close $out;
    }
    my $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/device-state");
    my $basic = $mgr->basic_config();
    my $existing_options = $mgr->option_config('device_setup', 'existing');
    my %existing_values = map { $_->{key} => $_->{value} } @{$existing_options->{fields}};
    is($existing_values{onlinedischarge_calibration}, '1', 'reads flag syntax with an explicit one');
    like($existing_values{OTHER_OVERRIDES}, qr/override\.battery\.type = "old type" # preserve note/,
        'lists additional overrides and their inline comments');
    unlike($existing_values{OTHER_OVERRIDES}, qr/override\.battery\.charge\.low/,
        'omits separately managed battery threshold overrides');
    $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%existing_values));
    ok(!-e "$tmp/device-state/pending.json", 'unchanged explicit flags retain their original syntax');
    my %legacy_values = %existing_values;
    delete @legacy_values{qw(driver port)};
    $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%legacy_values));
    ok(!-e "$tmp/device-state/pending.json", 'older device clients preserve driver and port');
    my %bad = %existing_values;
    $bad{driver} = "usbhid-ups\nport = injected";
    ok(!eval { $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%bad)); 1 },
        'rejects invalid driver without staging device settings');
    ok(!-e "$tmp/device-state/pending.json", 'invalid connection leaves no staged edits');
    %bad = %existing_values;
    $bad{port} = '';
    ok(!eval { $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%bad)); 1 },
        'rejects a blank UPS port');
    %bad = %existing_values;
    $bad{OTHER_OVERRIDES} = "override.device.model = x\noverride.device.model = y";
    ok(!eval { $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%bad)); 1 },
        'rejects duplicate override directives');
    $bad{OTHER_OVERRIDES} = "override.battery.charge.low = 5";
    ok(!eval { $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%bad)); 1 },
        'rejects separately managed overrides in the freeform box');
    $bad{OTHER_OVERRIDES} = "override.device.model = x\nport = injected";
    ok(!eval { $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%bad)); 1 },
        'rejects non-override directives in the freeform box');
    ok(!eval { $mgr->stage_device('existing', 'usbhid-ups', 'auto', $basic->{nut_digest}, $basic->{ups_digest}); 1 },
        'refuses duplicate UPS names');
    ok(!eval { $mgr->stage_device('new', 'usbhid-ups', 'auto', $basic->{nut_digest}, $basic->{ups_digest}, "051d\nport = hacked"); 1 },
        'rejects injected identifier directives');
    ok(!eval {
        $mgr->stage_device('new', 'usbhid-ups', 'auto', $basic->{nut_digest}, $basic->{ups_digest});
        1;
    }, 'refuses a second local UPS even with a different name');
    like($@, qr/Only one local UPS is supported/, 'directs multiple-device configuration to the advanced editor');
    ok(!-e "$tmp/device-state/pending.json", 'rejecting a second UPS leaves no staged edits');

    my $create_dir = "$tmp/create-device";
    mkdir $create_dir or die $!;
    for my $fixture (['nut.conf', "MODE=standalone\n"], ['ups.conf', "# keep globals\n"]) {
        open my $out, '>', "$create_dir/$fixture->[0]" or die $!;
        print {$out} $fixture->[1];
        close $out;
    }
    my $creator = PVE::PVEMods::UPS::Manager->new(config_dir => $create_dir, state_dir => "$tmp/create-state");
    my $empty = $creator->basic_config();
    $creator->stage_device('new', 'usbhid-ups', 'auto', $empty->{nut_digest}, $empty->{ups_digest},
        '051D', '0002', 'serial-1', 'APC "UPS"');
    my $created = $creator->read_config('ups.conf', 1);
    like($created->{text}, qr/# keep globals\n\n\[new\]\n.*vendorid = "051D".*desc = "APC \\"UPS\\""/s,
        'stages the first local UPS and escapes values while preserving global settings');
    $mgr->stage_config('ups.conf', "$original\n$created->{text}", $basic->{ups_digest}, 0, 1);
    ok(!eval { $mgr->stage_device('next', 'usbhid-ups', 'auto', $basic->{nut_digest}, $basic->{ups_digest}); 1 },
        'rejects stale snapshots');
    open my $in, '<', "$dir/ups.conf" or die $!;
    is(do { local $/; <$in> }, $original, 'device creation leaves live configuration untouched');
    close $in;

    my $options = $mgr->option_config('device_setup', 'new');
    my %values = map { $_->{key} => $_->{value} } @{$options->{fields}};
    $values{pollonly} = '1';
    $values{lbrb_log_delay_sec} = '3';
    $values{lbrb_log_delay_without_calibrating} = '1';
    $values{onlinedischarge_calibration} = '1';
    $values{'override.battery.mfr.date'} = '2025/09/05';
    $mgr->stage_options('device_setup', 'new', $options->{digest}, encode_json(\%values));
    my $setup_text = $mgr->read_config('ups.conf', 1)->{text};
    like($setup_text, qr/^pollonly$/m, 'stages pollonly as a NUT flag');
    like($setup_text, qr/^onlinedischarge_calibration$/m, 'stages calibration flag');
    like($setup_text, qr/^lbrb_log_delay_sec = 3$/m, 'stages battery delay');
    like($setup_text, qr{^override\.battery\.mfr\.date = "2025/09/05"$}m, 'stages battery date override');
    like($setup_text, qr/\Q$original\E/, 'device settings leave the existing section unchanged');
    my $reloaded = $mgr->option_config('device_setup', 'new');
    my %reloaded = map { $_->{key} => $_->{value} } @{$reloaded->{fields}};
    is($reloaded{pollonly}, '1', 'reads staged flags');
    is($reloaded{'override.battery.mfr.date'}, '2025/09/05', 'reads staged text values');
    $existing_options = $mgr->option_config('device_setup', 'existing');
    %existing_values = map { $_->{key} => $_->{value} } @{$existing_options->{fields}};
    $existing_values{driver} = 'nutdrv_qx';
    $existing_values{port} = '/dev/ttyS0';
    $existing_values{OTHER_OVERRIDES} = "override.battery.type = \"new type\" # new note\noverride.device.serial = 123";
    $mgr->stage_options('device_setup', 'existing', $existing_options->{digest}, encode_json(\%existing_values));
    my $overrides_text = $mgr->read_config('ups.conf', 1)->{text};
    like($overrides_text, qr/^driver = nutdrv_qx # driver note$/m, 'stages driver with device edits and preserves comment');
    like($overrides_text, qr{^port = /dev/ttyS0 # port note$}m, 'stages port with device edits and preserves comment');
    like($overrides_text, qr/override\.battery\.type = "new type" # new note\nsecret = untouched/,
        'updates an override in place without moving unrelated lines');
    unlike($overrides_text, qr/override\.device\.model = old/, 'removes an override omitted from the editor');
    like($overrides_text, qr/override\.device\.serial = 123/, 'adds another override');
    like($overrides_text, qr/override\.battery\.charge\.low = 50/, 'leaves separately managed thresholds unchanged');
    like($overrides_text, qr/\[new\].*override\.battery\.mfr\.date = "2025\/09\/05"/s,
        'leaves another device section unchanged');
    open my $external, '>>', "$dir/ups.conf" or die $!;
    print {$external} "# external edit\n";
    close $external;
    my $conflicted = $mgr->basic_config();
    ok(!eval { $mgr->stage_device('next', 'usbhid-ups', 'auto', $conflicted->{nut_digest}, $conflicted->{ups_digest}); 1 },
        'does not overwrite an external UPS configuration change');
}

{
    my $dir = "$tmp/device-scan";
    mkdir $dir or die $!;
    for my $fixture (['nut.conf', "MODE=netserver\n"], ['ups.conf', "# empty\n"]) {
        open my $out, '>', "$dir/$fixture->[0]" or die $!;
        print {$out} $fixture->[1];
        close $out;
    }
    my $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/scan-state");
    no warnings qw(redefine once);
    my @commands;
    local *PVE::Tools::run_command = sub {
        my ($command, %opts) = @_;
        push @commands, $command;
        if ($command->[1] eq '-a') {
            $opts{outfunc}->('USB');
        } else {
            $opts{outfunc}->($_) for ('[nutdev-usb1]', 'driver = "usbhid-ups"', 'port = "auto"',
                'vendorid = "051D"', 'productid = "0002"', 'serial = "1234"', 'product = "Back-UPS"');
        }
    };
    my $scan = $mgr->scan_usb();
    is_deeply(\@commands, [['/usr/bin/nut-scanner', '-a'], ['/usr/bin/nut-scanner', '-q', '-U', '-N']],
        'USB scan uses a single USB selector and checks availability');
    is($scan->{devices}[0]{serial}, '1234', 'returns scanner device identifiers');
    is($scan->{devices}[0]{product}, 'Back-UPS', 'returns scanner device description');
    ok(!-e "$tmp/scan-state/pending.json", 'USB scanning does not stage or apply configuration');
    local *PVE::Tools::run_command = sub { my ($command, %opts) = @_; $opts{outfunc}->('OLDNUT'); };
    ok(!eval { $mgr->scan_usb(); 1 }, 'reports unavailable USB scanner support');
    local *PVE::Tools::run_command = sub { die "scan failed\n"; };
    ok(!eval { $mgr->scan_usb(); 1 }, 'reports scanner failures');
    my $basic = $mgr->basic_config();
    $mgr->stage_basic('netclient', undef, undef, undef, $basic->{nut_digest}, $basic->{ups_digest});
    $basic = $mgr->basic_config();
    ok(!eval { $mgr->stage_device('new', 'usbhid-ups', 'auto', $basic->{nut_digest}, $basic->{ups_digest}); 1 },
        'does not add local devices in client mode');
    ok(!eval { $mgr->scan_usb(); 1 }, 'does not scan in client mode');
}

{
    my $dir = "$tmp/options";
    mkdir $dir or die $!;
    my %fixture = (
        'upsd.conf' => "# server comment\nLISTEN 127.0.0.1 3493\nLISTEN ::1\nMAXAGE 15\nother = untouched\n",
        'upsmon.conf' => "MONITOR rack\@localhost 1 monitor old-secret primary # keep comment\nPOLLFREQ 5\nDEADTIME 15\nNOTIFYFLAG ONLINE SYSLOG\nNOTIFYFLAG ONBATT SYSLOG+WALL\n",
        'ups.conf' => "[rack]\ndriver = usbhid-ups\nport = auto\npollinterval = 2\n[other]\ndriver = blazer_ser\nport = /dev/ttyS0\n",
    );
    for my $file (keys %fixture) {
        open my $out, '>', "$dir/$file" or die $!;
        print {$out} $fixture{$file};
        close $out;
    }
    my $opts = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/options-state");
    my $initial_monitors = $opts->monitor_config();
    $opts->stage_credential('monitor', $initial_monitors->{digest}, 'monitor', undef, 'primary', 'rack@localhost', 1);
    ok(!-e "$tmp/options-state/pending.json", 'an unchanged monitor does not create staged changes');
    my $server = $opts->option_config('server');
    my %fields = map { $_->{key} => $_->{value} } @{$server->{fields}};
    is($fields{LISTEN}, "127.0.0.1 3493\n::1", 'reads multiple server listeners');
    $fields{LISTEN} = "127.0.0.1 3493\n192.0.2.1 3493";
    $fields{MAXAGE} = '20';
    $opts->stage_options('server', undef, $server->{digest}, encode_json(\%fields));
    my $server_text = $opts->read_config('upsd.conf', 1)->{text};
    like($server_text, qr/LISTEN 192\.0\.2\.1 3493/, 'stages multiple listeners');
    like($server_text, qr/# server comment.*MAXAGE 20\nother = untouched/s, 'preserves other server settings and comments');
    like($server_text, qr/\n\z/, 'preserves a final newline when editing directives');
    ok(!eval { $opts->stage_options('server', undef, $server->{digest}, encode_json(\%fields)); 1 },
        'rejects stale structured settings');
    my $device = $opts->option_config('device', 'rack');
    my %device_fields = map { $_->{key} => $_->{value} } @{$device->{fields}};
    $device_fields{pollfreq} = '30';
    $opts->stage_options('device', 'rack', $device->{digest}, encode_json(\%device_fields));
    my $device_text = $opts->read_config('ups.conf', 1)->{text};
    like($device_text, qr/\[rack\]\npollfreq = 30\n/, 'adds the option in the selected device section');
    like($device_text, qr/\[other\]\ndriver = blazer_ser/, 'leaves other devices unchanged');
    my $notifications = $opts->option_config('notifications');
    my %notify = map { $_->{key} => $_->{value} } @{$notifications->{fields}};
    $notify{NOTIFYFLAG} = "ONLINE SYSLOG\nONBATT SYSLOG+EXEC";
    $opts->stage_options('notifications', undef, $notifications->{digest}, encode_json(\%notify));
    like($opts->read_config('upsmon.conf', 1)->{text}, qr/NOTIFYFLAG ONBATT SYSLOG\+EXEC/,
        'stages notification actions');
    $notifications = $opts->option_config('notifications');
    $notify{NOTIFYFLAG} = 'ONBATT IGNORE+EXEC';
    ok(!eval { $opts->stage_options('notifications', undef, $notifications->{digest}, encode_json(\%notify)); 1 },
        'rejects conflicting notification actions');
    my $monitors = $opts->monitor_config();
    is($monitors->{monitors}[0]{username}, 'monitor', 'exposes the monitor username');
    unlike(encode_json($monitors), qr/old-secret/, 'does not expose monitor passwords');
    $opts->stage_credential('monitor', $monitors->{digest}, 'updated', undef, 'secondary', 'rack@localhost', 1);
    my $monitor_text = $opts->read_config('upsmon.conf', 1)->{text};
    like($monitor_text, qr/MONITOR rack\@localhost 1 updated old-secret secondary # keep comment/,
        'updates monitor settings while preserving password and inline comment');
    $monitors = $opts->monitor_config();
    ok(!eval { $opts->stage_credential('monitor', $monitors->{digest}, 'new', undef, 'secondary', 'new@localhost', 1); 1 },
        'requires a password for a new monitor');
    open my $original, '<', "$dir/upsmon.conf" or die $!;
    my $live_monitor = do { local $/; <$original> };
    close $original;
    is($live_monitor, $fixture{'upsmon.conf'}, 'structured staging leaves live files untouched');
}

{
    my $dir = "$tmp/thresholds";
    mkdir $dir or die $!;
    my $original = "[rack]\ndriver = usbhid-ups\nport = auto\n"
        . "override.battery.charge.low = 50 # existing setting\n"
        . "[other]\ndriver = usbhid-ups\nport = auto\nignorelb\n";
    open my $out, '>', "$dir/ups.conf" or die $!;
    print {$out} $original;
    close $out;
    my $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/threshold-state");
    my $config = $mgr->option_config('thresholds', 'rack');
    my %values = map { $_->{key} => $_->{value} } @{$config->{fields}};
    is($values{ignorelb}, '0', 'reports the UPS low-battery signal as the default');
    is($values{'override.battery.charge.low'}, '50', 'reads existing charge thresholds');
    is($values{'override.battery.runtime.low'}, '', 'reports a missing runtime override as blank');
    $values{ignorelb} = '1';
    $values{'override.battery.runtime.low'} = '600';
    $mgr->stage_options('thresholds', 'rack', $config->{digest}, encode_json(\%values));
    my $staged = $mgr->read_config('ups.conf', 1)->{text};
    like($staged, qr/\[rack\][^\[]*^ignorelb$/m, 'stages ignorelb only for the selected UPS');
    like($staged, qr/override\.battery\.runtime\.low = 600/, 'stages the runtime threshold');
    like($staged, qr/override\.battery\.charge\.low = 50 # existing setting/, 'preserves existing threshold comments');
    like($staged, qr/\[other\]\ndriver = usbhid-ups\nport = auto\nignorelb\n\z/, 'preserves other UPS sections');
    ok(!eval { $mgr->stage_options('thresholds', 'rack', $config->{digest}, encode_json(\%values)); 1 },
        'rejects stale threshold edits');
    $config = $mgr->option_config('thresholds', 'rack');
    $values{'override.battery.charge.low'} = '101';
    ok(!eval { $mgr->stage_options('thresholds', 'rack', $config->{digest}, encode_json(\%values)); 1 },
        'rejects a charge threshold above 100 percent');
    $values{'override.battery.charge.low'} = '40';
    ok(!eval { $mgr->stage_options('thresholds', 'rack', $config->{digest}, encode_json(\%values)); 1 },
        'refuses to remove an existing threshold comment');
    $values{'override.battery.charge.low'} = '50';
    $values{ignorelb} = '0';
    $mgr->stage_options('thresholds', 'rack', $config->{digest}, encode_json(\%values));
    $staged = $mgr->read_config('ups.conf', 1)->{text};
    unlike($staged, qr/\[rack\][^\[]*^ignorelb$/m, 'restores the UPS low-battery signal');
    open my $in, '<', "$dir/ups.conf" or die $!;
    is(do { local $/; <$in> }, $original, 'staging thresholds leaves the live configuration unchanged');
    close $in;
    $mgr->discard();
    open $out, '>', "$dir/ups.conf" or die $!;
    print {$out} "[rack]\ndriver = usbhid-ups\nport = auto\nignorelb = no\n";
    close $out;
    ok(!eval { $mgr->option_config('thresholds', 'rack'); 1 },
        'rejects unsupported ignorelb syntax rather than misrepresenting the shutdown source');
    open $out, '>', "$dir/ups.conf" or die $!;
    print {$out} "[rack]\ndriver = usbhid-ups\nport = auto\nignorelb\nignorelb\n";
    close $out;
    ok(!eval { $mgr->option_config('thresholds', 'rack'); 1 },
        'rejects ambiguous duplicate low-battery flags');
}

{
    my $dir = "$tmp/server-users";
    mkdir $dir or die $!;
    my $path = "$dir/upsd.users";
    my $original = "[monitor]\npassword = hidden-monitor\nupsmon master\n"
        . "[admin]\npassword = hidden-admin\nactions = set\ninstcmds = all\ncustom = keep\n";
    open my $out, '>', $path or die $!;
    print {$out} $original;
    close $out;
    my $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/server-user-state");
    my $view = $mgr->user_config();
    is(scalar @{$view->{users}}, 2, 'lists server users');
    is($view->{users}[0]{role}, 'primary', 'normalizes the legacy monitoring role');
    is($view->{users}[1]{commands}, 'all', 'reads instant-command permissions');
    unlike(encode_json($view), qr/hidden-monitor|hidden-admin|password/, 'server user response excludes passwords');
    $mgr->stage_user($view->{digest}, 'newuser', 'new-secret', 'secondary', 1, 1, "test.panel.start\nshutdown.return", 1);
    my $staged = $mgr->read_config('upsd.users', 1)->{text};
    like($staged, qr/\[newuser\]\npassword = new-secret\nupsmon secondary\nactions = set\nactions = fsd\ninstcmds = test\.panel\.start\ninstcmds = shutdown\.return/,
        'stages a new user with monitoring and control permissions');
    open my $in, '<', $path or die $!;
    is(do { local $/; <$in> }, $original, 'staging a user does not change the live server configuration');
    close $in;
    ok(!eval { $mgr->stage_user($view->{digest}, 'newuser', 'secret', 'none', 0, 0, '', 1); 1 },
        'rejects stale user edits');
    $view = $mgr->user_config();
    ok(!eval { $mgr->stage_user($view->{digest}, 'admin', 'secret', 'none', 0, 0, '', 1); 1 },
        'does not overwrite an existing account when creating a user');
    ok(!eval { $mgr->stage_user($view->{digest}, 'another', undef, 'none', 0, 0, '', 1); 1 },
        'requires a password for a new server user');
    ok(!eval { $mgr->stage_user($view->{digest}, 'admin', undef, 'none', 0, 0, "all\nbad;command", 0); 1 },
        'rejects invalid command names');
    ok(!eval { $mgr->stage_user($view->{digest}, 'missing', undef, 'none', 0, 0, '', 0); 1 },
        'rejects editing a missing account');
    $mgr->stage_user($view->{digest}, 'admin', undef, 'none', 0, 1, 'test.panel.start', 0);
    $staged = $mgr->read_config('upsd.users', 1)->{text};
    my ($admin) = $staged =~ /(\[admin\][^\[]*)/s;
    like($admin, qr/password = hidden-admin/, 'preserves an existing password when omitted');
    like($admin, qr/actions = fsd/, 'stages forced-shutdown permission');
    like($admin, qr/custom = keep/, 'preserves unrelated account settings');
    unlike($admin, qr/actions = set/, 'removes unselected SET permission');
    open $out, '>>', $path or die $!;
    print {$out} "# external change\n";
    close $out;
    $view = $mgr->user_config();
    ok($view->{conflict}, 'reports external changes to the staged user file');
    ok(!eval { $mgr->stage_user($view->{digest}, 'admin', undef, 'none', 0, 0, '', 0); 1 },
        'rejects user changes over an external edit');
    $mgr->discard();
    open $out, '>', $path or die $!;
    print {$out} "[admin]\npassword = hidden-admin\nactions = set # keep comment\n";
    close $out;
    $view = $mgr->user_config();
    ok(!eval { $mgr->stage_user($view->{digest}, 'admin', undef, 'none', 0, 0, '', 0); 1 },
        'rejects changes that would remove inline comments');
}

{
    my $dir = "$tmp/shutdown-toggle";
    mkdir $dir or die $!;
    my $path = "$dir/upsmon.conf";
    open my $out, '>', $path or die $!;
    print {$out} "POLLFREQ 5\n";
    close $out;
    my $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/shutdown-toggle-state");
    my $host = $mgr->option_config('shutdown_host');
    my %values = map { $_->{key} => $_->{value} } @{$host->{fields}};
    $values{LOCAL_SHUTDOWN} = '0';
    $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values));
    my $disabled = $mgr->read_config('upsmon.conf', 1)->{text};
    like($disabled, qr/^# PVE-MODS-UPS-LOCAL-SHUTDOWN -\nSHUTDOWNCMD "\/bin\/true"$/m,
        'preserves an absent shutdown directive');
    $mgr->discard();
    open $out, '>', $path or die $!;
    print {$out} $disabled;
    close $out;
    $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/shutdown-toggle-state");
    $host = $mgr->option_config('shutdown_host');
    %values = map { $_->{key} => $_->{value} } @{$host->{fields}};
    is($values{LOCAL_SHUTDOWN}, '0', 'recognizes disabled state from live config after reopening');
    is($values{SHUTDOWNCMD}, '', 'retains the originally absent directive');
    $values{SHUTDOWNCMD} = '/sbin/shutdown -h +1';
    $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values));
    $host = $mgr->option_config('shutdown_host');
    my %edited = map { $_->{key} => $_->{value} } @{$host->{fields}};
    is($edited{LOCAL_SHUTDOWN}, '0', 'editing the saved command leaves local shutdown disabled');
    is($edited{SHUTDOWNCMD}, $values{SHUTDOWNCMD}, 'persists edits to the saved command');
    like($mgr->read_config('upsmon.conf', 1)->{text}, qr/^SHUTDOWNCMD "\/bin\/true"$/m,
        'editing the saved command keeps the staged live directive as a no-op');
    $mgr->discard();
    $host = $mgr->option_config('shutdown_host');
    %values = map { $_->{key} => $_->{value} } @{$host->{fields}};
    $values{LOCAL_SHUTDOWN} = '1';
    $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values));
    is($mgr->read_config('upsmon.conf', 1)->{text}, "POLLFREQ 5\n",
        'reenabling restores an absent directive without changing other settings');
    $mgr->discard();
    $disabled =~ s/SHUTDOWNCMD "\/bin\/true"/SHUTDOWNCMD "\/sbin\/shutdown -h now"/;
    open $out, '>', $path or die $!;
    print {$out} $disabled;
    close $out;
    ok(!eval { $mgr->option_config('shutdown_host'); 1 },
        'rejects a marker that does not match the live shutdown command');
    open $out, '>', $path or die $!;
    print {$out} "# PVE-MODS-UPS-LOCAL-SHUTDOWN -\n# PVE-MODS-UPS-LOCAL-SHUTDOWN -\nSHUTDOWNCMD \"/bin/true\"\n";
    close $out;
    ok(!eval { $mgr->option_config('shutdown_host'); 1 }, 'rejects duplicate shutdown markers');
}

{
    my $dir = "$tmp/shutdown-actions";
    mkdir $dir or die $!;
    my $monitor = "SHUTDOWNCMD \"/sbin/shutdown -h now\"\nPOWERDOWNFLAG /etc/killpower\nPOLLFREQ 5\n";
    my $devices = "[rack]\ndriver = usbhid-ups\nport = auto\nsdorder = -1\n"
        . "[other]\ndriver = usbhid-ups\nport = auto\n";
    for my $fixture (['upsmon.conf', $monitor], ['ups.conf', $devices]) {
        open my $out, '>', "$dir/$fixture->[0]" or die $!;
        print {$out} $fixture->[1];
        close $out;
    }
    my $mgr = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/shutdown-action-state");
    my $host = $mgr->option_config('shutdown_host');
    my %values = map { $_->{key} => $_->{value} } @{$host->{fields}};
    is($values{LOCAL_SHUTDOWN}, '1', 'local shutdown command is initially enabled');
    is($values{SHUTDOWNCMD}, '/sbin/shutdown -h now', 'reads the configured shutdown command');
    is($values{POWERDOWNFLAG}, '/etc/killpower', 'reads an unquoted power-down flag');
    $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values));
    ok(!-e "$tmp/shutdown-action-state/pending.json", 'unchanged shutdown settings do not stage changes');
    $values{SHUTDOWNCMD} = '/sbin/shutdown -h now; echo "stopped"';
    $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values));
    my $text = $mgr->read_config('upsmon.conf', 1)->{text};
    like($text, qr/SHUTDOWNCMD "\/sbin\/shutdown -h now; echo \\"stopped\\""/,
        'stages a safely quoted shutdown command');
    like($text, qr/POWERDOWNFLAG \/etc\/killpower\nPOLLFREQ 5/, 'preserves unrelated monitor directives');
    $host = $mgr->option_config('shutdown_host');
    my %roundtrip = map { $_->{key} => $_->{value} } @{$host->{fields}};
    is($roundtrip{SHUTDOWNCMD}, $values{SHUTDOWNCMD}, 'quoted shutdown commands round-trip');
    $values{LOCAL_SHUTDOWN} = '0';
    $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values));
    $text = $mgr->read_config('upsmon.conf', 1)->{text};
    like($text, qr/^# PVE-MODS-UPS-LOCAL-SHUTDOWN [A-Za-z0-9+\/=]+\nSHUTDOWNCMD "\/bin\/true"$/m,
        'stages a local-only no-op and saves the command');
    $host = $mgr->option_config('shutdown_host');
    %roundtrip = map { $_->{key} => $_->{value} } @{$host->{fields}};
    is($roundtrip{LOCAL_SHUTDOWN}, '0', 'reports the local command as disabled');
    is($roundtrip{SHUTDOWNCMD}, $values{SHUTDOWNCMD}, 'preserves the original command while disabled');
    $values{LOCAL_SHUTDOWN} = '1';
    $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values));
    $text = $mgr->read_config('upsmon.conf', 1)->{text};
    like($text, qr/SHUTDOWNCMD "\/sbin\/shutdown -h now; echo \\"stopped\\""/,
        'reenabling restores the configured command');
    unlike($text, qr/PVE-MODS-UPS-LOCAL-SHUTDOWN/, 'reenabling removes the marker');
    $host = $mgr->option_config('shutdown_host');
    $values{POWERDOWNFLAG} = 'relative/path';
    ok(!eval { $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values)); 1 },
        'rejects a relative power-down flag path');
    $values{POWERDOWNFLAG} = "/etc/killpower\nPOLLFREQ 1";
    ok(!eval { $mgr->stage_options('shutdown_host', undef, $host->{digest}, encode_json(\%values)); 1 },
        'rejects injected configuration directives');
    my $ups = $mgr->option_config('shutdown_ups', 'rack');
    my %ups_values = map { $_->{key} => $_->{value} } @{$ups->{fields}};
    is($ups_values{sdorder}, '-1', 'reads an excluded UPS shutdown order');
    $ups_values{sdcommands} = 'shutdown.return,shutdown.stayoff';
    $ups_values{offdelay} = '20';
    $ups_values{ondelay} = '-1';
    $mgr->stage_options('shutdown_ups', 'rack', $ups->{digest}, encode_json(\%ups_values));
    $text = $mgr->read_config('ups.conf', 1)->{text};
    like($text, qr/sdcommands = "shutdown\.return,shutdown\.stayoff"/, 'stages UPS shutdown commands');
    like($text, qr/ondelay = -1/, 'stages driver-specific negative delay');
    like($text, qr/\[other\]\ndriver = usbhid-ups\nport = auto\n\z/, 'preserves other UPS sections');
    $ups = $mgr->option_config('shutdown_ups', 'rack');
    $ups_values{ondelay} = '-2';
    ok(!eval { $mgr->stage_options('shutdown_ups', 'rack', $ups->{digest}, encode_json(\%ups_values)); 1 },
        'rejects unsupported negative delays');
    $ups_values{ondelay} = '-1';
    $ups_values{sdcommands} = 'shutdown.return;other';
    ok(!eval { $mgr->stage_options('shutdown_ups', 'rack', $ups->{digest}, encode_json(\%ups_values)); 1 },
        'rejects invalid UPS command lists');
    open my $in, '<', "$dir/upsmon.conf" or die $!;
    is(do { local $/; <$in> }, $monitor, 'staging shutdown actions leaves the live monitor configuration untouched');
    close $in;
}

{
    my $dir = "$tmp/option-syntax";
    mkdir $dir or die $!;
    open my $out, '>', "$dir/upsd.conf" or die $!;
    print {$out} "MAXAGE \"15\"\n";
    close $out;
    my $opts = PVE::PVEMods::UPS::Manager->new(config_dir => $dir, state_dir => "$tmp/syntax-state");
    ok(!eval { $opts->option_config('server'); 1 },
        'unsupported numeric syntax is rejected before the GUI can coerce it');
    open $out, '>', "$dir/upsd.conf" or die $!;
    print {$out} "MAXAGE 15 # retain\n";
    close $out;
    my $server = $opts->option_config('server');
    ok(!eval { $opts->stage_options('server', undef, $server->{digest},
        encode_json({ MAXAGE => '20', MAXCONN => '', LISTEN => '' })); 1 },
        'editing an inline-commented directive is refused rather than losing its comment');
    $opts->stage_options('server', undef, $server->{digest},
        encode_json({ MAXAGE => '15', MAXCONN => '10', LISTEN => '' }));
    is($opts->read_config('upsd.conf', 1)->{text}, "MAXAGE 15 # retain\nMAXCONN 10\n",
        'adding a directive preserves unrelated inline comments and final newline');
}

{
    local $version_output{'/usr/sbin/upsd'} = 'Network UPS Tools upsd 2.8.3 release';
    my $dir = "$tmp/versions";
    mkdir $dir or die $!;
    open my $out, '>', "$dir/ups.conf" or die $!;
    print {$out} "[rack]\ndriver = usbhid-ups\nport = auto\n";
    close $out;
    my $service_calls = 0;
    my $mgr = PVE::PVEMods::UPS::Manager->new(
        config_dir => $dir, state_dir => "$tmp/version-state", services => sub { $service_calls++ },
    );
    my $config = $mgr->read_config('ups.conf');
    $mgr->stage_config('ups.conf', "$config->{text}\n# staged\n", $config->{digest}, 0);
    my $version = $mgr->version_check();
    ok(!$version->{tested}, 'an untested server version requires a warning even with a tested client');
    ok(!eval { $mgr->apply(1); 1 }, 'untested versions require separate confirmation');
    like($@, qr/confirm the version warning/, 'explains the missing version confirmation');
    ok(!eval { $mgr->apply(1, 1, 'stale'); 1 }, 'rejects a stale version acknowledgement');
    is($service_calls, 0, 'version checks prevent service changes before acknowledgement');
    ok($mgr->read_config('ups.conf')->{staged}, 'version rejection preserves staged changes');
    $mgr->apply(1, 1, $version->{digest});
    is($service_calls, 1, 'accepts acknowledgement of the current untested version');

    local $version_output{'/usr/sbin/upsd'} = undef;
    $config = $mgr->read_config('ups.conf');
    $mgr->stage_config('ups.conf', "$config->{text}\n# next\n", $config->{digest}, 0);
    my $unknown = $mgr->version_check();
    ok(!$unknown->{tested} && @{$unknown->{errors}}, 'reports unavailable version information as untested');
    ok(!eval { $mgr->apply(1, 1, $version->{digest}); 1 }, 'a previous version acknowledgement cannot cover a failed query');
    ok(!eval { $mgr->apply(1, 0, undef, 1); 1 }, 'unknown-version acceptance still requires warning confirmation');
    $mgr->apply(1, 1, undef, 1);
    is($service_calls, 2, 'accepts explicit confirmation when version information is unavailable');
}

{
    my $dir = "$tmp/services";
    mkdir $dir or die $!;
    my %active = map { $_ => 'inactive' } qw(nut.target nut-driver.target nut-server.service nut-monitor.service);
    my @actions;
    my $services = PVE::PVEMods::UPS::Manager->new(
        config_dir => $dir, state_dir => "$tmp/services-state",
        systemctl => sub {
            my (@args) = @_;
            my $unit = $args[-1];
            return 'loaded' if $args[0] eq 'show' && $args[1] eq '--property=LoadState';
            return 'enabled' if $args[0] eq 'show' && $args[1] eq '--property=UnitFileState';
            return $active{$unit} if $args[0] eq 'show' && $args[1] eq '--property=ActiveState';
            push @actions, join(' ', @args);
            $active{$unit} = $args[0] eq 'start' ? 'active' : 'inactive';
            return '';
        },
    );
    is(scalar @{$services->service_status()->{units}}, 4, 'reports NUT unit states');
    ok(!eval { $services->service_action('nut-monitor.service', 'start', 0); 1 },
        'service actions require confirmation');
    ok(!eval { $services->service_action('unrelated.service', 'stop', 1); 1 },
        'service actions reject unrelated units');
    open my $conf, '>', "$dir/upsd.conf" or die $!;
    print {$conf} "MAXAGE 15\n";
    close $conf;
    my $server = $services->option_config('server');
    $services->stage_options('server', undef, $server->{digest},
        encode_json({ MAXAGE => '20', MAXCONN => '', LISTEN => '' }));
    ok(!eval { $services->service_action('nut-monitor.service', 'start', 1); 1 },
        'service actions are blocked while changes are staged');
    is(scalar @actions, 0, 'blocked service actions do not invoke systemctl');
    $services->discard();
    $services->service_action('nut-monitor.service', 'start', 1);
    is($active{'nut-monitor.service'}, 'active', 'starts the selected unit');
    $services->service_action('nut-monitor.service', 'stop', 1);
    is_deeply(\@actions, ['start nut-monitor.service', 'stop nut-monitor.service'],
        'service actions do not alter boot enablement');
}

done_testing();
