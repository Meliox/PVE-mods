use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;

BEGIN {
    $INC{'PVE/AccessControl.pm'} = __FILE__;
    $INC{'PVE/Cluster.pm'} = __FILE__;
}
{
    package PVE::AccessControl;
    sub check_user_enabled {
        my ($cfg, $user) = @_;
        my $entry = $cfg->{users}{$user};
        return $entry && $entry->{enable} && (!$entry->{expire} || $entry->{expire} > time);
    }
}
{
    package PVE::Cluster;
    our $users = { users => {
        'admin@oidc' => { enable => 1, groups => { trusted => 1, old_upgrade => 1 } },
        'disabled@oidc' => { enable => 0, groups => { trusted => 1 } },
        'expired@oidc' => { enable => 1, expire => 1, groups => { trusted => 1 } },
        'other@oidc' => { enable => 1, groups => { other => 1 } },
    } };
    sub cfs_read_file { return $users; }
}
require "$FindBin::Bin/../../../src/modules/oidc_access_policy/files/OIDCAccessPolicy.pm";

my $dir = tempdir(CLEANUP => 1);
local $PVE::PVEMods::OIDCAccessPolicy::main_config = "$dir/main.conf";
local $PVE::PVEMods::OIDCAccessPolicy::access_config = "$dir/access.conf";
sub write_file {
    my ($path, $text) = @_;
    open(my $fh, '>', $path) or die $!;
    print {$fh} $text or die $!;
    close($fh) or die $!;
}
sub main_config {
    write_file($PVE::PVEMods::OIDCAccessPolicy::main_config, "[modules]\noidc_access_policy=$_[0]\n");
}
sub access_config {
    write_file($PVE::PVEMods::OIDCAccessPolicy::access_config, "[access]\n$_[0]");
}

ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'ups'), 'missing policy denies access');
main_config(1);
access_config("group=trusted\nupgrade=1\nshell=0\nups=1\n");
ok(PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'ups'), 'trusted enabled user may manage UPS');
ok(PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'upgrade'), 'shared group can use enabled console');
ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'shell'), 'feature switches are independent');
for my $user ('disabled@oidc', 'expired@oidc', 'other@oidc', 'admin@oidc!token') {
    ok(!PVE::PVEMods::OIDCAccessPolicy::allowed($user, 'ups'), "$user is denied");
}
access_config("group=other\nupgrade=1\nshell=1\nups=1\n");
ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'ups'), 'group changes take effect immediately');
main_config(0);
ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('other@oidc', 'ups'), 'disabled module denies access');
main_config(2);
ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('other@oidc', 'ups'), 'incompatible module denies access');
main_config(1);
access_config("upgrade=1\nupgrade_groups=old_upgrade\nshell=1\nshell_groups=other\n");
ok(PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'upgrade'), 'legacy upgrade group remains effective');
ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'shell'), 'legacy shell group is not merged');
ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'ups'), 'legacy configuration never grants UPS access');
access_config("group=\nupgrade=1\nupgrade_groups=old_upgrade\n");
ok(!PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'upgrade'), 'explicit empty shared group disables legacy fallback');
access_config("group=trusted\ngroup=other\nups=1\n");
ok(!eval { PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'ups'); 1 }, 'duplicate keys fail closed');
like($@, qr/Duplicate access policy key group/, 'malformed policy is reported');
access_config("group=trusted,other\nups=1\n");
ok(!eval { PVE::PVEMods::OIDCAccessPolicy::allowed('admin@oidc', 'ups'); 1 }, 'multiple shared groups are rejected');
like($@, qr/Invalid trusted Proxmox group/, 'invalid group is reported');
done_testing();
