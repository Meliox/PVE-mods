use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;

my $source = "$FindBin::Bin/../../../src/modules/ups/files";
require "$source/UpsEdit.pm";
$INC{'PVE/PVEMods/UPS/Edit.pm'} = "$source/UpsEdit.pm";
require "$source/UpsManager.pm";

for my $legacy (
    [setup => { units => { 'nut-monitor.service' => { active => 'inactive', enabled => 'disabled' } } }],
    [policy => { active => 'inactive', enabled => 'masked' }],
) {
    my ($type, $data) = @$legacy;
    my $tmp = tempdir(CLEANUP => 1);
    mkdir "$tmp/config" or die $!;
    mkdir "$tmp/state", 0700 or die $!;
    open my $conf, '>', "$tmp/config/ups.conf" or die $!;
    print {$conf} "[rack]\ndriver = usbhid-ups\nport = auto\n";
    close $conf or die $!;
    my $service_calls = 0;
    my $manager = PVE::PVEMods::UPS::Manager->new(
        config_dir => "$tmp/config", state_dir => "$tmp/state",
        systemctl => sub { $service_calls++; return 'loaded'; },
    );
    my $journal = "$tmp/state/recovery.json";
    PVE::PVEMods::UPS::Manager::_save_json($journal, { files => {}, $type => $data });
    open my $in, '<', $journal or die $!;
    my $original = do { local $/; <$in> };
    close $in or die $!;

    ok(!eval { $manager->read_config('ups.conf'); 1 }, "$type recovery blocks configuration reads");
    like($@, qr/Legacy UPS recovery data.*manually/s, 'reports that manual review is required');
    ok(!eval { $manager->discard(); 1 }, "$type recovery blocks discarding");
    ok(!eval { $manager->service_action('nut-monitor.service', 'stop', 1); 1 },
        "$type recovery blocks service changes");
    is($service_calls, 0, 'does not invoke systemctl while recovery data exists');
    open $in, '<', $journal or die $!;
    is(do { local $/; <$in> }, $original, 'leaves legacy recovery data unchanged');
    close $in or die $!;
    unlink $journal or die $!;
    ok(defined($manager->read_config('ups.conf')->{digest}), 'configuration is accessible after manual removal');
}

done_testing();
