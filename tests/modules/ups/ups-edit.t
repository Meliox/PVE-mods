use strict;
use warnings;
use Test::More;
use FindBin;

require "$FindBin::Bin/../../../src/modules/ups/files/UpsEdit.pm";

my $original = <<'NUT';
# password in a comment must not be sent
[ups]
driver = usbhid-ups
port = auto
password = very-secret
unknown_driver_option = secret-data
desc = "quoted and potentially sensitive"
NUT
my $masked = PVE::PVEMods::UPS::Edit::mask_config('ups.conf', $original);
unlike($masked->{text}, qr/very-secret|secret-data|password in a comment/, 'hides sensitive and unknown lines');
like($masked->{text}, qr/driver = usbhid-ups/, 'shows supported device settings');
my $comments = "# first comment\n\n# second comment\n[ups]\ndriver = usbhid-ups\nport = auto\n";
my $compact = PVE::PVEMods::UPS::Edit::mask_config('ups.conf', $comments);
is(scalar(() = $compact->{text} =~ /PVE-MODS-KEEP-/g), 1, 'collapses consecutive comments and blank lines');
is(PVE::PVEMods::UPS::Edit::restore_config('ups.conf', $comments, $compact->{text}, $compact->{digest}, 0),
    $comments, 'restores collapsed comments and whitespace exactly');
my $edited = $masked->{text};
$edited =~ s/port = auto/port = \/dev\/ttyS0/;
is(
    PVE::PVEMods::UPS::Edit::restore_config('ups.conf', $original, $edited, $masked->{digest}, 0),
    $original =~ s/port = auto/port = \/dev\/ttyS0/r,
    'preserves hidden lines byte-for-byte while editing visible lines',
);

my $deleted = $edited;
$deleted =~ s/^# PVE-MODS-KEEP-4\n//m;
ok(!eval { PVE::PVEMods::UPS::Edit::restore_config('ups.conf', $original, $deleted, $masked->{digest}, 0); 1 },
    'rejects accidental removal of a hidden credential');
unlike(
    PVE::PVEMods::UPS::Edit::restore_config('ups.conf', $original, $deleted, $masked->{digest}, 1),
    qr/very-secret/, 'allows explicitly confirmed removal of a hidden line',
);
ok(!eval { PVE::PVEMods::UPS::Edit::restore_config('ups.conf', "$original\n", $edited, $masked->{digest}, 0); 1 },
    'rejects concurrent configuration changes');
ok(!eval { PVE::PVEMods::UPS::Edit::restore_config('ups.conf', $original, "$edited\n# PVE-MODS-KEEP-999", $masked->{digest}, 0); 1 },
    'rejects forged hidden-line markers');
ok(!eval { PVE::PVEMods::UPS::Edit::mask_config('../shadow', ''); 1 }, 'rejects arbitrary paths');
my $monitor = PVE::PVEMods::UPS::Edit::mask_config(
    'upsmon.conf', "MONITOR rack\@localhost 1 admin secret primary\nMINSUPPLIES 1\n");
unlike($monitor->{text}, qr/secret/, 'never returns MONITOR credentials');
like($monitor->{text}, qr/MINSUPPLIES 1/, 'shows nonsecret shutdown settings');
like($monitor->{text}, qr/MONITOR rack\@localhost 1 admin PVE-MODS-SECRET-0 primary/,
    'shows monitoring settings while masking the password');
my $monitor_text = $monitor->{text} =~ s/MONITOR rack\@localhost 1/MONITOR rack\@localhost 0/r;
like(
    PVE::PVEMods::UPS::Edit::restore_config('upsmon.conf',
        "MONITOR rack\@localhost 1 admin secret primary\nMINSUPPLIES 1\n",
        $monitor_text, $monitor->{digest}, 0),
    qr/MONITOR rack\@localhost 0 admin secret primary/,
    'preserves a hidden password when monitoring settings change',
);
my $without_password = $monitor_text =~ s/PVE-MODS-SECRET-0/replacement/r;
ok(!eval {
    PVE::PVEMods::UPS::Edit::restore_config('upsmon.conf',
        "MONITOR rack\@localhost 1 admin secret primary\nMINSUPPLIES 1\n",
        $without_password, $monitor->{digest}, 0);
    1;
}, 'requires confirmation before replacing a hidden secret');
my $marker_password = "MONITOR rack\@localhost 1 admin PVE-MODS-SECRET-3 primary\n";
my $marker_view = PVE::PVEMods::UPS::Edit::mask_config('upsmon.conf', $marker_password);
is(PVE::PVEMods::UPS::Edit::restore_config('upsmon.conf',
    $marker_password, $marker_view->{text}, $marker_view->{digest}, 0), $marker_password,
    'preserves passwords that contain marker-like text');

done_testing();
