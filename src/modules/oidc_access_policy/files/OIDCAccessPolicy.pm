package PVE::PVEMods::OIDCAccessPolicy;

use strict;
use warnings;
use Errno qw(ENOENT);
use PVE::AccessControl ();
use PVE::Cluster ();

our $main_config = '/etc/pve-mods/pve-mods.conf';
our $access_config = '/etc/pve-mods/conf.d/oidc_access_policy.conf';

sub _section {
    my ($path, $wanted) = @_;
    if (!open(my $fh, '<', $path)) {
        return undef if $! == ENOENT;
        die "Cannot read access policy $path: $!\n";
    } else {
        my (%values, $section);
        while (my $line = <$fh>) {
            if ($line =~ /^\s*\[([^\]]+)\]\s*$/) {
                $section = $1;
            } elsif (defined($section) && $section eq $wanted
                && $line =~ /^\s*([A-Za-z_]+)\s*=\s*(.*?)\s*$/) {
                die "Duplicate access policy key $1 in $path\n" if exists $values{$1};
                $values{$1} = $2;
            }
        }
        close($fh) or die "Cannot close access policy $path: $!\n";
        return \%values;
    }
}

sub allowed {
    my ($user, $feature) = @_;
    die "Unsupported access policy feature\n"
        unless defined($feature) && $feature =~ /\A(?:upgrade|shell|ups)\z/;
    return 0 if !defined($user) || $user =~ /!/;
    my $modules = _section($main_config, 'modules');
    return 0 unless $modules && ($modules->{oidc_access_policy} // '') eq '1';
    my $access = _section($access_config, 'access');
    return 0 unless $access && ($access->{$feature} // '') eq '1';
    my @groups;
    if (exists($access->{group})) {
        my $group = $access->{group};
        return 0 unless length($group);
        die "Invalid trusted Proxmox group in $access_config\n"
            unless $group =~ /\A[A-Za-z0-9._-]+\z/;
        @groups = ($group);
    } else {
        my $legacy = $feature eq 'ups' ? '' : ($access->{"${feature}_groups"} // '');
        @groups = grep { length($_) } split(/[\s,]+/, $legacy);
    }
    return 0 unless @groups;
    my $usercfg = PVE::Cluster::cfs_read_file('user.cfg');
    return 0 unless PVE::AccessControl::check_user_enabled($usercfg, $user, 1);
    my $memberships = $usercfg->{users}->{$user}->{groups} // {};
    return scalar(grep { $memberships->{$_} } @groups) ? 1 : 0;
}

1;
