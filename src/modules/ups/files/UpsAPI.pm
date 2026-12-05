package PVE::PVEMods::UPS::API;

use strict;
use warnings;
use PVE::Exception qw(raise_perm_exc);
use PVE::JSONSchema qw(get_standard_option);
use PVE::RPCEnvironment;

sub register {
    my ($class) = @_;

    $class->register_method({
        name => 'pve_mods_ups',
        path => 'pve-mods-ups',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => {
            check => ['perm', '/nodes/{node}', ['Sys.Audit']],
        },
        description => 'Get locally connected or client-monitored UPS status from NUT.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
            },
        },
        returns => {
            type => 'object',
            properties => {
                devices => { type => 'array', items => { type => 'object', properties => {} } },
                errors => { type => 'array', items => { type => 'string' } },
            },
        },
        code => sub {
            require PVE::PVEMods::UpsStatus;
            return PVE::PVEMods::UpsStatus::get_ups();
        },
    });

    my $pve_mods_nut_files = [qw(nut.conf ups.conf upsd.conf upsd.users upsmon.conf upssched.conf)];
    my $pve_mods_ups_allowed = sub {
        my ($user) = @_;
        return 1 if $user eq 'root@pam';
        require PVE::PVEMods::OIDCAccessPolicy;
        return PVE::PVEMods::OIDCAccessPolicy::allowed($user, 'ups');
    };
    my $pve_mods_nut_manager = sub {
        my $user = PVE::RPCEnvironment::get()->get_user();
        raise_perm_exc('NUT management access is not allowed') unless $pve_mods_ups_allowed->($user);
        require PVE::PVEMods::UPS::Manager;
        return PVE::PVEMods::UPS::Manager->new(
            config_dir => '/etc/nut',
            state_dir => '/var/lib/pve-mods/ups',
        );
    };

    $class->register_method({
        name => 'pve_mods_ups_capability',
        path => 'pve-mods-ups-capability',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Audit']] },
        description => 'Check whether the current user can manage NUT on this node.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => { type => 'object', properties => { manage => { type => 'boolean' } } },
        code => sub {
            my ($param) = @_;
            my $rpcenv = PVE::RPCEnvironment::get();
            my $user = $rpcenv->get_user();
            my $allowed = $pve_mods_ups_allowed->($user)
                && $rpcenv->check($user, "/nodes/$param->{node}", ['Sys.Modify'], 1);
            return { manage => $allowed ? 1 : 0 };
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_pending',
        path => 'pve-mods-ups-pending',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Check whether any NUT configuration changes are staged.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => { type => 'object', properties => { staged => { type => 'boolean' } } },
        code => sub { return $pve_mods_nut_manager->()->staged_status(); },
    });

    $class->register_method({
        name => 'pve_mods_ups_config',
        path => 'pve-mods-ups-config',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Read local NUT configuration, redacted by default.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
                file => { type => 'string', enum => $pve_mods_nut_files, description => 'NUT configuration file.' },
                raw => { type => 'boolean', optional => 1, description => 'Return unredacted configuration, including secrets.' },
            },
        },
        returns => {
            type => 'object',
            properties => {
                text => { type => 'string' },
                digest => { type => 'string' },
                staged => { type => 'boolean' },
                conflict => { type => 'boolean' },
            },
        },
        code => sub {
            my ($param) = @_;
            return $pve_mods_nut_manager->()->read_config($param->{file}, $param->{raw});
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_config_stage',
        path => 'pve-mods-ups-config',
        method => 'PUT',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Stage local NUT configuration without applying it.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
                file => { type => 'string', enum => $pve_mods_nut_files, description => 'NUT configuration file.' },
                text => { type => 'string', maxLength => 1048576, sensitive => 1, description => 'Edited configuration.' },
                digest => { type => 'string', pattern => '[a-f0-9]{64}', description => 'Configuration digest.' },
                'allow-remove' => { type => 'boolean', optional => 1, description => 'Allow removal of hidden lines.' },
                raw => { type => 'boolean', optional => 1, description => 'Stage unredacted configuration.' },
            },
        },
        returns => { type => 'null' },
        code => sub {
            my ($param) = @_;
            $pve_mods_nut_manager->()->stage_config(
                $param->{file}, $param->{text}, $param->{digest}, $param->{'allow-remove'}, $param->{raw},
            );
            return undef;
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_basic',
        path => 'pve-mods-ups-basic',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Read common NUT settings without credentials.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => {
            type => 'object',
            properties => {
                mode => { type => 'string' },
                devices => { type => 'array', items => { type => 'object', properties => {
                    name => { type => 'string' }, driver => { type => 'string' }, port => { type => 'string' },
                } } },
                nut_digest => { type => 'string' }, ups_digest => { type => 'string' },
                staged => { type => 'boolean' }, conflict => { type => 'boolean' },
            },
        },
        code => sub { return $pve_mods_nut_manager->()->basic_config(); },
    });

    $class->register_method({
        name => 'pve_mods_ups_devices',
        path => 'pve-mods-ups-devices',
        method => 'POST',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Stage a new local NUT device.',
        parameters => { additionalProperties => 0, properties => {
            node => get_standard_option('pve-node'),
            name => { type => 'string', pattern => '[A-Za-z0-9._-]{1,64}' },
            driver => { type => 'string', pattern => '[A-Za-z0-9_-]{1,64}' },
            port => { type => 'string', pattern => '[A-Za-z0-9_./:-]{1,128}' },
            nut_digest => { type => 'string', pattern => '[a-f0-9]{64}' },
            ups_digest => { type => 'string', pattern => '[a-f0-9]{64}' },
            vendorid => { type => 'string', maxLength => 2048, optional => 1 },
            productid => { type => 'string', maxLength => 2048, optional => 1 },
            serial => { type => 'string', maxLength => 2048, optional => 1 },
            desc => { type => 'string', maxLength => 2048, optional => 1 },
            vendor => { type => 'string', maxLength => 2048, optional => 1 },
            product => { type => 'string', maxLength => 2048, optional => 1 },
        } },
        returns => { type => 'null' },
        code => sub {
            my ($param) = @_;
            $pve_mods_nut_manager->()->stage_device(
                @{$param}{qw(name driver port nut_digest ups_digest vendorid productid serial desc vendor product)});
            return undef;
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_scan',
        path => 'pve-mods-ups-scan',
        method => 'POST',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Discover USB UPS devices using NUT.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => { type => 'object', properties => {
            devices => { type => 'array', items => { type => 'object', properties => {
                name => { type => 'string' }, driver => { type => 'string' }, port => { type => 'string' },
                vendorid => { type => 'string' }, productid => { type => 'string' }, serial => { type => 'string' },
                vendor => { type => 'string' }, product => { type => 'string' },
            } } },
            warnings => { type => 'array', items => { type => 'string' } },
        } },
        code => sub { return $pve_mods_nut_manager->()->scan_usb(); },
    });

    $class->register_method({
        name => 'pve_mods_ups_version',
        path => 'pve-mods-ups-version',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Read installed NUT client and server versions.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => { type => 'object', properties => {
            client => { type => 'string' }, server => { type => 'string' },
            tested => { type => 'boolean' }, digest => { type => 'string' },
            errors => { type => 'array', items => { type => 'string' } },
        } },
        code => sub { return $pve_mods_nut_manager->()->version_check(); },
    });

    $class->register_method({
        name => 'pve_mods_ups_basic_stage',
        path => 'pve-mods-ups-basic',
        method => 'PUT',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Stage common NUT settings without applying them.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
                mode => { type => 'string', enum => [qw(none standalone netserver netclient)] },
                name => { type => 'string', pattern => '[A-Za-z0-9._-]{1,64}', optional => 1 },
                driver => { type => 'string', pattern => '[A-Za-z0-9_-]{1,64}', optional => 1 },
                port => { type => 'string', pattern => '[A-Za-z0-9_./:-]{1,128}', optional => 1 },
                nut_digest => { type => 'string', pattern => '[a-f0-9]{64}' },
                ups_digest => { type => 'string', pattern => '[a-f0-9]{64}' },
            },
        },
        returns => { type => 'null' },
        code => sub {
            my ($param) = @_;
            $pve_mods_nut_manager->()->stage_basic(@{$param}{qw(mode name driver port nut_digest ups_digest)});
            return undef;
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_config_action',
        path => 'pve-mods-ups-config',
        method => 'POST',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Apply or discard staged local NUT configuration.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
                action => { type => 'string', enum => [qw(apply discard)], description => 'Configuration action.' },
                confirm => { type => 'boolean', optional => 1, description => 'Confirm service interruption and shutdown risk.' },
                version_ack => { type => 'boolean', optional => 1, description => 'Confirm use of untested or unavailable NUT versions.' },
                version_digest => { type => 'string', pattern => '[a-f0-9]{64}', optional => 1 },
                version_unknown => { type => 'boolean', optional => 1, description => 'Confirm that the version check was unavailable.' },
            },
        },
        returns => { type => 'string' },
        code => sub {
            my ($param) = @_;
            my $manager = $pve_mods_nut_manager->();
            die "Unsupported UPS configuration action\n"
                if $param->{action} ne 'apply' && $param->{action} ne 'discard';
            die "Applying NUT changes requires explicit confirmation\n"
                if $param->{action} eq 'apply' && !$param->{confirm};
            my $rpcenv = PVE::RPCEnvironment::get();
            return $rpcenv->fork_worker('pve-mods-ups', undef, $rpcenv->get_user(), sub {
                if ($param->{action} eq 'discard') {
                    $manager->discard();
                } else {
                    $manager->apply(@{$param}{qw(confirm version_ack version_digest version_unknown)});
                }
            });
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_users',
        path => 'pve-mods-ups-users',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Read NUT server users without passwords.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => { type => 'object', properties => {
            users => { type => 'array', items => { type => 'object', properties => {
                username => { type => 'string' }, role => { type => 'string' },
                allow_set => { type => 'boolean' }, allow_fsd => { type => 'boolean' },
                commands => { type => 'string' },
            } } },
            digest => { type => 'string' }, staged => { type => 'boolean' }, conflict => { type => 'boolean' },
        } },
        code => sub { return $pve_mods_nut_manager->()->user_config(); },
    });

    $class->register_method({
        name => 'pve_mods_ups_users_write',
        path => 'pve-mods-ups-users',
        method => 'POST',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Stage NUT server user credentials and permissions.',
        parameters => { additionalProperties => 0, properties => {
            node => get_standard_option('pve-node'),
            digest => { type => 'string', pattern => '[a-f0-9]{64}' },
            username => { type => 'string', maxLength => 64 },
            password => { type => 'string', maxLength => 256, sensitive => 1, optional => 1 },
            role => { type => 'string', enum => [qw(none primary secondary)] },
            allow_set => { type => 'boolean' }, allow_fsd => { type => 'boolean' },
            commands => { type => 'string', maxLength => 8192 },
            create => { type => 'boolean' },
        } },
        returns => { type => 'null' },
        code => sub {
            my ($param) = @_;
            $pve_mods_nut_manager->()->stage_user(
                @{$param}{qw(digest username password role allow_set allow_fsd commands create)},
            );
            return undef;
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_credential',
        path => 'pve-mods-ups-credential',
        method => 'POST',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Stage NUT user or monitoring credentials.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
                kind => { type => 'string', enum => [qw(user monitor)], description => 'Credential type.' },
                digest => { type => 'string', pattern => '[a-f0-9]{64}', description => 'Configuration digest.' },
                username => { type => 'string', maxLength => 64, description => 'NUT username.' },
                password => { type => 'string', maxLength => 256, sensitive => 1, optional => 1, description => 'New NUT password; omit to preserve an existing monitor password.' },
                role => { type => 'string', enum => [qw(primary secondary)], description => 'NUT monitoring role.' },
                system => { type => 'string', maxLength => 128, optional => 1, description => 'UPS system identifier.' },
                power => { type => 'integer', minimum => 0, maximum => 999, optional => 1, description => 'UPS power value.' },
            },
        },
        returns => { type => 'null' },
        code => sub {
            my ($param) = @_;
            $pve_mods_nut_manager->()->stage_credential(
                @{$param}{qw(kind digest username password role system power)},
            );
            return undef;
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_options',
        path => 'pve-mods-ups-options',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Read structured NUT settings.',
        parameters => { additionalProperties => 0, properties => {
            node => get_standard_option('pve-node'),
            group => { type => 'string', enum => [qw(server timing notifications device device_setup thresholds shutdown_host shutdown_ups)] },
            name => { type => 'string', maxLength => 64, optional => 1 },
        } },
        returns => { type => 'object', properties => {
            fields => { type => 'array', items => { type => 'object', properties => {
                key => { type => 'string' }, value => { type => 'string' },
            } } },
            digest => { type => 'string' }, staged => { type => 'boolean' }, conflict => { type => 'boolean' },
        } },
        code => sub {
            my ($param) = @_;
            return $pve_mods_nut_manager->()->option_config(@{$param}{qw(group name)});
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_options_stage',
        path => 'pve-mods-ups-options',
        method => 'PUT',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Stage structured NUT settings.',
        parameters => { additionalProperties => 0, properties => {
            node => get_standard_option('pve-node'),
            group => { type => 'string', enum => [qw(server timing notifications device device_setup thresholds shutdown_host shutdown_ups)] },
            name => { type => 'string', maxLength => 64, optional => 1 },
            digest => { type => 'string', pattern => '[a-f0-9]{64}' },
            values => { type => 'string', maxLength => 32768, sensitive => 1 },
            create => { type => 'boolean', optional => 1 },
            nut_digest => { type => 'string', pattern => '[a-f0-9]{64}', optional => 1 },
        } },
        returns => { type => 'null' },
        code => sub {
            my ($param) = @_;
            $pve_mods_nut_manager->()->stage_options(@{$param}{qw(group name digest values create nut_digest)});
            return undef;
        },
    });

    $class->register_method({
        name => 'pve_mods_ups_monitors',
        path => 'pve-mods-ups-monitors',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Read UPS monitor connections without passwords.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => { type => 'object', properties => {
            monitors => { type => 'array', items => { type => 'object', properties => {
                system => { type => 'string' }, power => { type => 'integer' },
                username => { type => 'string' }, role => { type => 'string' },
            } } },
            digest => { type => 'string' }, staged => { type => 'boolean' }, conflict => { type => 'boolean' },
        } },
        code => sub { return $pve_mods_nut_manager->()->monitor_config(); },
    });

    $class->register_method({
        name => 'pve_mods_ups_services',
        path => 'pve-mods-ups-services',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Read NUT service states.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => { type => 'object', properties => {
            units => { type => 'array', items => { type => 'object', properties => {
                unit => { type => 'string' }, active => { type => 'string' }, enabled => { type => 'string' },
            } } },
        } },
        code => sub { return $pve_mods_nut_manager->()->service_status(); },
    });

    $class->register_method({
        name => 'pve_mods_ups_service_action',
        path => 'pve-mods-ups-services',
        method => 'POST',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Modify']] },
        description => 'Start or stop a NUT service.',
        parameters => { additionalProperties => 0, properties => {
            node => get_standard_option('pve-node'),
            unit => { type => 'string', enum => [qw(nut.target nut-driver.target nut-server.service nut-monitor.service)] },
            action => { type => 'string', enum => [qw(start stop)] },
            confirm => { type => 'boolean' },
        } },
        returns => { type => 'string' },
        code => sub {
            my ($param) = @_;
            my $manager = $pve_mods_nut_manager->();
            die "Changing NUT service state requires confirmation\n" unless $param->{confirm};
            my $rpcenv = PVE::RPCEnvironment::get();
            return $rpcenv->fork_worker('pve-mods-ups', undef, $rpcenv->get_user(), sub {
                $manager->service_action(@{$param}{qw(unit action confirm)});
            });
        },
    });
}

sub index_entries {
    return map { { name => $_ } } qw(
        pve-mods-ups
        pve-mods-ups-capability
        pve-mods-ups-basic
        pve-mods-ups-devices
        pve-mods-ups-scan
        pve-mods-ups-version
        pve-mods-ups-options
        pve-mods-ups-monitors
        pve-mods-ups-users
        pve-mods-ups-services
        pve-mods-ups-pending
        pve-mods-ups-config
        pve-mods-ups-credential
    );
}

1;
