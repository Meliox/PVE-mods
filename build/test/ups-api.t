use strict;
use warnings;
use Test::More;
use FindBin;

use PVE::RESTHandler;
use PVE::JSONSchema;

my $path = "$ENV{PVE_UPS_PATCH_ROOT}/usr/share/perl5/PVE/API2/Nodes.pm";
open my $fh, '<', $path or die "Cannot open patched Nodes.pm: $!";
my $source = do { local $/; <$fh> };
close $fh;
my ($nodeinfo) = $source =~ /\A(.*?)^package PVE::API2::Nodes;/ms;
my ($registration) = $nodeinfo =~ /(require PVE::PVEMods::UPS::API;\nPVE::PVEMods::UPS::API::register\(__PACKAGE__\);)/;
die "UPS registration is missing from the node API\n" unless defined $registration;

my $api = "$FindBin::Bin/../../src/modules/ups/files/UpsAPI.pm";
require $api;
$INC{'PVE/PVEMods/UPS/API.pm'} = $api;
{
    package PVE::UPS::RouteTest;
    use base qw(PVE::RESTHandler);
    use PVE::JSONSchema qw(get_standard_option);
    eval $registration;
    die $@ if $@;
}

my ($class, $method) = PVE::UPS::RouteTest->find_handler('GET', '/pve-mods-ups', {});
is($class, 'PVE::UPS::RouteTest', 'UPS endpoint is registered under the node API');
is($method->{proxyto}, 'node', 'UPS requests are proxied to the selected node');
is_deeply($method->{permissions}{check}, ['perm', '/nodes/{node}', ['Sys.Audit']],
    'UPS endpoint requires node-scoped audit permission');
ok($method->{protected}, 'status runs in the privileged daemon to read monitor configuration');
eval { PVE::JSONSchema::validate_method_info($method) };
is($@, '', 'UPS endpoint schema is valid');

my ($index_registration) = $nodeinfo =~ /(__PACKAGE__->register_method\(\{\n\s*name => 'index',.*?^\}\);)/ms;
die "Node index registration is missing\n" unless defined $index_registration;
{
    package PVE::UPS::RouteTest;
    eval $index_registration;
    die $@ if $@;
}
my (undef, $index) = PVE::UPS::RouteTest->find_handler('GET', '/', {});
my $entries = $index->{code}->({ node => 'pve' });
is_deeply([map { $_->{name} } grep { $_->{name} =~ /^pve-mods-ups/ } @$entries], [
    qw(pve-mods-ups pve-mods-ups-basic pve-mods-ups-devices pve-mods-ups-scan pve-mods-ups-version
       pve-mods-ups-options pve-mods-ups-monitors pve-mods-ups-users pve-mods-ups-services
       pve-mods-ups-pending pve-mods-ups-config pve-mods-ups-credential),
], 'node index advertises the same UPS paths');
for my $request (['GET', '/pve-mods-ups-setup'], ['POST', '/pve-mods-ups-setup'],
                 ['POST', '/pve-mods-ups-policy']) {
    my ($route_class) = PVE::UPS::RouteTest->find_handler(@$request, {});
    ok(!$route_class, "$request->[0] $request->[1] is not registered");
}
for my $request (['GET', '/pve-mods-ups-pending'],
                 ['GET', '/pve-mods-ups-config'], ['PUT', '/pve-mods-ups-config'],
                 ['GET', '/pve-mods-ups-basic'], ['PUT', '/pve-mods-ups-basic'], ['GET', '/pve-mods-ups-version'],
                 ['POST', '/pve-mods-ups-devices'], ['POST', '/pve-mods-ups-scan'],
                 ['GET', '/pve-mods-ups-options'], ['PUT', '/pve-mods-ups-options'],
                 ['GET', '/pve-mods-ups-monitors'], ['GET', '/pve-mods-ups-services'],
                 ['GET', '/pve-mods-ups-users'], ['POST', '/pve-mods-ups-users'],
                 ['POST', '/pve-mods-ups-services'],
                 ['POST', '/pve-mods-ups-config'], ['POST', '/pve-mods-ups-credential']) {
    my ($route_class, $config_method) = PVE::UPS::RouteTest->find_handler(@$request, {});
    is($route_class, 'PVE::UPS::RouteTest', "$request->[0] $request->[1] is registered");
    ok($config_method->{protected}, 'configuration runs in the privileged daemon');
    is($config_method->{proxyto}, 'node', 'configuration is proxied to the selected node');
    is_deeply($config_method->{permissions}{check}, ['perm', '/nodes/{node}', ['Sys.Modify']],
        'configuration requires node modification permission');
    eval { PVE::JSONSchema::validate_method_info($config_method) };
    is($@, '', 'configuration endpoint schema is valid');
}
my (undef, $put) = PVE::UPS::RouteTest->find_handler('PUT', '/pve-mods-ups-config', {});
ok($put->{parameters}{properties}{text}{sensitive}, 'edited configuration is marked sensitive');
my (undef, $credentials) = PVE::UPS::RouteTest->find_handler('POST', '/pve-mods-ups-credential', {});
ok($credentials->{parameters}{properties}{password}{sensitive}, 'credential password is marked sensitive');
my (undef, $users_write) = PVE::UPS::RouteTest->find_handler('POST', '/pve-mods-ups-users', {});
ok($users_write->{parameters}{properties}{password}{sensitive}, 'server user password is marked sensitive');
eval {
    PVE::JSONSchema::validate({
        node => 'pve', digest => 'a' x 64, username => 'monitor', role => 'secondary',
        allow_set => 0, allow_fsd => 0, commands => '', create => 0,
    }, $users_write->{parameters});
};
is($@, '', 'server user updates accept no instant commands or password');
my (undef, $options) = PVE::UPS::RouteTest->find_handler('PUT', '/pve-mods-ups-options', {});
ok($options->{parameters}{properties}{values}{sensitive}, 'structured settings payload is marked sensitive');
my (undef, $read_options) = PVE::UPS::RouteTest->find_handler('GET', '/pve-mods-ups-options', {});
for my $method ($read_options, $options) {
    for my $group (qw(device_setup thresholds shutdown_host shutdown_ups)) {
        ok(grep($_ eq $group, @{$method->{parameters}{properties}{group}{enum}}),
            "$group settings are accepted by the structured endpoint");
    }
}

{
    package PVE::UPS::TestRPC;
    sub get_user { return 'admin@pve'; }
}
{
    no warnings qw(redefine once);
    local *PVE::RPCEnvironment::get = sub { bless {}, 'PVE::UPS::TestRPC' };
    for my $request (['GET', '/pve-mods-ups-pending'],
                     ['GET', '/pve-mods-ups-config'], ['PUT', '/pve-mods-ups-config'],
                     ['GET', '/pve-mods-ups-basic'], ['PUT', '/pve-mods-ups-basic'], ['GET', '/pve-mods-ups-version'],
                     ['POST', '/pve-mods-ups-devices'], ['POST', '/pve-mods-ups-scan'],
                     ['GET', '/pve-mods-ups-options'], ['PUT', '/pve-mods-ups-options'],
                     ['GET', '/pve-mods-ups-monitors'], ['GET', '/pve-mods-ups-services'],
                     ['GET', '/pve-mods-ups-users'], ['POST', '/pve-mods-ups-users'],
                     ['POST', '/pve-mods-ups-services'],
                     ['POST', '/pve-mods-ups-config'], ['POST', '/pve-mods-ups-credential']) {
        my (undef, $config_method) = PVE::UPS::RouteTest->find_handler(@$request, {});
        my $ok = eval { $config_method->{code}->({ action => 'discard' }); 1 };
        ok(!$ok, "$request->[0] $request->[1] rejects non-root users");
        like("$@", qr/Only root\@pam/, 'rejects before accessing configuration');
    }
}

{
    package PVE::UPS::RootRPC;
    our $worker;
    sub get_user { return 'root@pam'; }
    sub fork_worker {
        my ($self, $type, $id, $user, $code) = @_;
        die 'Invalid UPS worker' unless $type eq 'pve-mods-ups' && $user eq 'root@pam';
        $worker = $code;
        return 'UPID:test';
    }
}
{
    package PVE::UPS::TestManager;
    our $action;
    sub staged_status { return { staged => 1 }; }
    sub discard { $action = 'discard'; }
    sub apply { $action = 'apply'; }
    sub service_action { $action = 'service'; }
}
{
    no warnings qw(redefine once);
    local $INC{'PVE/PVEMods/UPS/Manager.pm'} = __FILE__;
    local *PVE::RPCEnvironment::get = sub { bless {}, 'PVE::UPS::RootRPC' };
    local *PVE::PVEMods::UPS::Manager::new = sub { bless {}, 'PVE::UPS::TestManager' };
    my (undef, $pending) = PVE::UPS::RouteTest->find_handler('GET', '/pve-mods-ups-pending', {});
    is_deeply($pending->{code}->({}), { staged => 1 }, 'pending endpoint returns the staged configuration status');
    my (undef, $action) = PVE::UPS::RouteTest->find_handler('POST', '/pve-mods-ups-config', {});
    ok(!eval { $action->{code}->({ action => 'apply' }); 1 },
        'apply requires confirmation before spawning a task');
    for my $name (qw(recover invalid)) {
        local $PVE::UPS::RootRPC::worker;
        ok(!eval { $action->{code}->({ action => $name, confirm => 1 }); 1 },
            "$name is rejected as an unsupported configuration action");
        like($@, qr/Unsupported UPS configuration action/, 'unsupported action fails explicitly');
        ok(!defined($PVE::UPS::RootRPC::worker), 'unsupported action does not spawn a task');
    }
    for my $name (qw(discard apply)) {
        is($action->{code}->({ action => $name, confirm => 1 }), 'UPID:test', "$name returns a task identifier");
        $PVE::UPS::RootRPC::worker->();
        is($PVE::UPS::TestManager::action, $name, "$name runs in the task");
    }
    my (undef, $service) = PVE::UPS::RouteTest->find_handler('POST', '/pve-mods-ups-services', {});
    ok(!eval { $service->{code}->({}); 1 }, 'service actions require confirmation before spawning a task');
    is($service->{code}->({ unit => 'nut-monitor.service', action => 'stop', confirm => 1 }),
        'UPID:test', 'service action returns a task identifier');
    $PVE::UPS::RootRPC::worker->();
    is($PVE::UPS::TestManager::action, 'service', 'service action runs in the task');
}

done_testing();
