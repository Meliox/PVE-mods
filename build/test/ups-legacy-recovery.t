use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;

require "$FindBin::Bin/../../src/modules/ups/files/UpsManager.pm";

sub fixture {
    my $tmp = tempdir(CLEANUP => 1);
    mkdir "$tmp/config" or die $!;
    mkdir "$tmp/state", 0700 or die $!;
    my %active = map { $_ => 'active' }
        qw(nut.target nut-driver.target nut-driver-enumerator.service nut-server.service nut-monitor.service);
    my %enabled = map { $_ => 'enabled' } keys %active;
    my $manager = PVE::PVEMods::UPS::Manager->new(
        config_dir => "$tmp/config", state_dir => "$tmp/state",
        systemctl => sub {
            my ($action, @args) = @_;
            my $unit = $args[-1];
            return $enabled{$unit} if $action eq 'show' && $args[0] eq '--property=UnitFileState';
            $active{$unit} = 'inactive' if $action eq 'stop';
            $active{$unit} = 'active' if $action eq 'start' && $unit ne 'nut-driver-enumerator.service';
            $enabled{$unit} = 'disabled' if $action eq 'disable' || $action eq 'unmask';
            $enabled{$unit} = 'enabled' if $action eq 'enable';
            $enabled{$unit} = 'masked' if $action eq 'mask';
            return '';
        },
    );
    return ($manager, $tmp, \%active, \%enabled);
}

{
    my ($manager, $tmp, $active, $enabled) = fixture();
    my %units = map { $_ => { active => 'inactive', enabled => 'disabled' } } keys %$active;
    PVE::PVEMods::UPS::Manager::_save_json("$tmp/state/recovery.json", { files => {}, setup => { units => \%units } });
    PVE::PVEMods::UPS::Manager::_save_json("$tmp/state/guided.json", { name => 'legacy' });
    $manager->recover();
    is($active->{'nut-monitor.service'}, 'inactive', 'legacy setup recovery restores monitor state');
    is($enabled->{'nut-server.service'}, 'disabled', 'legacy setup recovery restores boot state');
    ok(!-e "$tmp/state/recovery.json" && !-e "$tmp/state/guided.json",
        'legacy setup recovery clears its journal and setup metadata');
}

{
    my ($manager, $tmp, $active, $enabled) = fixture();
    PVE::PVEMods::UPS::Manager::_save_json("$tmp/state/recovery.json",
        { files => {}, policy => { active => 'inactive', enabled => 'masked' } });
    $manager->recover();
    is($active->{'nut-monitor.service'}, 'inactive', 'legacy policy recovery stops the monitor');
    is($enabled->{'nut-monitor.service'}, 'masked', 'legacy policy recovery restores the mask');
    ok(!-e "$tmp/state/recovery.json", 'legacy policy recovery clears its journal');
}

done_testing();
