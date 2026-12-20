package PVE::PVEMods::Manager::API;

use strict;
use warnings;

use JSON::PP;
use PVE::Exception qw(raise_perm_exc raise_param_exc);
use PVE::JSONSchema qw(get_standard_option);
use PVE::RPCEnvironment;

# The user's { group => 1 } map from user.cfg; empty for disabled or unknown users.
sub user_groups {
    my ($user) = @_;
    require PVE::Cluster;
    require PVE::AccessControl;
    my $usercfg = PVE::Cluster::cfs_read_file('user.cfg');
    return {} if !PVE::AccessControl::check_user_enabled($usercfg, $user, 1);
    return $usercfg->{users}->{$user}->{groups} // {};
}

sub manager {
    require PVE::PVEMods::Manager;
    return PVE::PVEMods::Manager->new;
}

# Permission context for the calling user on a node.
sub caller_context {
    my ($node) = @_;
    my $rpcenv = PVE::RPCEnvironment::get();
    my $user = $rpcenv->get_user();
    my $has_modify = $rpcenv->check($user, "/nodes/$node", ['Sys.Modify'], 1) ? 1 : 0;
    return ($user, $has_modify, $user eq 'root@pam' ? {} : user_groups($user));
}

sub index_entries {
    return map { { name => $_ } } qw(pve-mods pve-mods-apply pve-mods-job);
}

sub register {
    my ($class) = @_;

    $class->register_method({
        name => 'pve_mods',
        path => 'pve-mods',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Audit']] },
        description => 'List the pve-mods modules with their state, settings and the caller\'s permissions.',
        parameters => { additionalProperties => 0, properties => { node => get_standard_option('pve-node') } },
        returns => {
            type => 'object',
            properties => {
                mods => { type => 'array', items => { type => 'object', properties => {} } },
                version => { type => 'string', optional => 1, description => 'Installed pve-mods package version.' },
                can_modify => { type => 'object', properties => {} },
            },
        },
        code => sub {
            my ($param) = @_;
            my ($user, $has_modify, $groups) = caller_context($param->{node});
            my $manager = manager();
            my $mods = $manager->list_mods;
            my %can = map {
                $_->{id} => ($manager->can_modify($user, $_->{id}, $has_modify, $groups) ? JSON::PP::true : JSON::PP::false)
            } @$mods;
            my $version = $manager->version;
            return {
                mods => $mods,
                can_modify => \%can,
                (defined($version) ? (version => $version) : ()),
            };
        },
    });

    $class->register_method({
        name => 'pve_mods_apply',
        path => 'pve-mods-apply',
        method => 'POST',
        protected => 1,
        proxyto => 'node',
        permissions => {
            user => 'all',
            description => 'root@pam, or members of an enabled oidc_console_access group with Sys.Modify; checked per module.',
        },
        description => 'Enable, disable or configure a module. '
            . 'The change runs as a detached job; poll pve-mods-job.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
                mod => { type => 'string', pattern => '[a-z][a-z0-9_]{0,63}', optional => 1, description => 'Module id.' },
                enabled => { type => 'boolean', optional => 1, description => 'Enable or disable the module.' },
                settings => { type => 'string', maxLength => 65536, optional => 1,
                    description => 'JSON object of "section.key" => value.' },
                retry => { type => 'boolean', optional => 1, description => 'Apply an enabled module whose patches are missing or incompatible again.' },
                'install-packages' => { type => 'boolean', optional => 1, description => 'Confirm installation of missing packages.' },
                'dry-run' => { type => 'boolean', optional => 1, description => 'Only report what would happen.' },
            },
        },
        returns => { type => 'object', properties => {} },
        code => sub {
            my ($param) = @_;
            my ($user, $has_modify, $groups) = caller_context($param->{node});
            my $manager = manager();

            raise_param_exc({ mod => 'mod is required' }) if !defined($param->{mod});
            raise_perm_exc('You may not change this module')
                if !$manager->can_modify($user, $param->{mod}, $has_modify, $groups);

            my $settings = {};
            if (defined($param->{settings})) {
                $settings = eval { JSON::PP->new->decode($param->{settings}) };
                raise_param_exc({ settings => 'settings must be a JSON object' }) if ref($settings) ne 'HASH';
            }

            my $result = eval {
                $manager->apply(
                    mod => $param->{mod},
                    enabled => $param->{enabled},
                    settings => $settings,
                    retry => $param->{retry},
                    install_packages => $param->{'install-packages'},
                    dry_run => $param->{'dry-run'},
                );
            };
            if (my $err = $@) {
                chomp($err);
                raise_param_exc({ settings => $err });
            }
            return $result;
        },
    });

    $class->register_method({
        name => 'pve_mods_job',
        path => 'pve-mods-job',
        method => 'GET',
        protected => 1,
        proxyto => 'node',
        permissions => { check => ['perm', '/nodes/{node}', ['Sys.Audit']] },
        description => 'Status and log of a change started by pve-mods-apply.',
        parameters => {
            additionalProperties => 0,
            properties => {
                node => get_standard_option('pve-node'),
                id => { type => 'string', pattern => '[0-9]{8}T[0-9]{6}-[0-9a-f]{8}', description => 'Job id.' },
            },
        },
        returns => { type => 'object', properties => {} },
        code => sub {
            my ($param) = @_;
            my $status = eval { manager()->job_status($param->{id}) };
            if (my $err = $@) {
                chomp($err);
                raise_param_exc({ id => $err });
            }
            return $status;
        },
    });

    return;
}

1;
