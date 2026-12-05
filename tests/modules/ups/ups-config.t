use strict;
use warnings;
use Test::More;
use FindBin;

require "$FindBin::Bin/../../../src/modules/ups/files/UpsConfig.pm";

my $config = <<'CONFIG';
# A global setting and a comment
maxretry = 3
[rack-ups] # primary UPS
  driver = usbhid-ups
  port = auto
  desc = "Rack #1 \"UPS\""
  vendorid = 1234
  ignored = "do not expose this"

[serial-ups]
  driver = blazer_ser # local serial driver
  port = /dev/serial/by-id/example
CONFIG

is_deeply(
    PVE::PVEMods::UPS::Config::parse_ups_conf($config),
    [
        { name => 'rack-ups', driver => 'usbhid-ups', port => 'auto', desc => 'Rack #1 "UPS"' },
        { name => 'serial-ups', driver => 'blazer_ser', port => '/dev/serial/by-id/example' },
    ],
    'extracts device identity without returning arbitrary driver options',
);

is_deeply(
    PVE::PVEMods::UPS::Config::parse_ups_conf("[unconfigured]\r\ndesc = \"\""),
    [{ name => 'unconfigured', desc => '' }],
    'retains incomplete sections and empty values',
);

is_deeply(PVE::PVEMods::UPS::Config::parse_ups_conf("# empty\n"), [], 'accepts no UPS sections');

for my $case (
    ["[a]\ndriver=x\ndriver=y\n", qr/Duplicate UPS driver/, 'duplicate field'],
    ["[a]\n[a]\n", qr/Duplicate UPS section/, 'duplicate section'],
    ["[a\n", qr/Invalid UPS section/, 'malformed section'],
    ["[a]\ndesc=\"unfinished\n", qr/Unterminated quoted value/, 'unterminated quote'],
    ["[a]\nport=\"abc\\q\"\n", qr/Unsupported escape/, 'unsupported escape'],
    ["[a]\nport=\"abc\" unexpected\n", qr/Unexpected text/, 'trailing quoted text'],
    ["[a]\nport=two words\n", qr/Invalid unquoted value/, 'unquoted whitespace'],
    ["[a]\ndriver usbhid-ups\n", qr/Invalid UPS directive/, 'malformed device directive'],
    ["[a]\nport=auto\0\n", qr/NUL byte/, 'NUL byte'],
) {
    my ($input, $error, $label) = @$case;
    my $ok = eval { PVE::PVEMods::UPS::Config::parse_ups_conf($input); 1 };
    ok(!$ok, "$label rejected");
    like($@, $error, "$label reports an error");
}

done_testing();
