package PVE::PVEMods::UPS::Config;

use strict;
use warnings;
use Exporter 'import';
use Socket qw(AF_INET6 inet_pton);

our @EXPORT_OK = qw(parse_ups_conf valid_monitor_system);

sub valid_monitor_system {
    my ($system) = @_;
    return 0 if !defined($system) || ref($system) || length($system) > 128;
    return 0 unless $system =~ /\A[A-Za-z0-9_][A-Za-z0-9._-]{0,63}(?:\@([A-Za-z0-9_][A-Za-z0-9._-]*|\[[0-9A-Fa-f:.]+\])(?::([0-9]{1,5}))?)?\z/;
    my ($host, $port) = ($1, $2);
    return 0 if defined($port) && ($port < 1 || $port > 65535);
    return 0 if defined($host) && $host =~ /^\[(.*)\]$/ && !inet_pton(AF_INET6, $1);
    return 1;
}

sub _value {
    my ($text, $line) = @_;
    $text =~ s/^\s+//;

    if ($text =~ s/^"//) {
        my $value = '';
        while (length $text) {
            my $char = substr($text, 0, 1, '');
            if ($char eq '"') {
                die "Unexpected text after quoted value on line $line\n"
                    unless $text =~ /^\s*(?:#.*)?$/;
                return $value;
            }
            if ($char eq '\\') {
                die "Incomplete escape on line $line\n" unless length $text;
                $char = substr($text, 0, 1, '');
                die "Unsupported escape on line $line\n"
                    unless $char eq '\\' || $char eq '"';
            }
            $value .= $char;
        }
        die "Unterminated quoted value on line $line\n";
    }

    $text =~ s/\s*(?:#.*)?$//;
    die "Invalid unquoted value on line $line\n" if $text =~ /[\s"\\]/;
    return $text;
}

sub parse_ups_conf {
    my ($text) = @_;
    die "UPS configuration must be a string\n" if !defined($text) || ref($text);
    die "UPS configuration contains a NUL byte\n" if $text =~ /\0/;

    my @devices;
    my %names;
    my ($device, %seen);
    my $line = 0;

    for my $entry (split /\n/, $text, -1) {
        ++$line;
        $entry =~ s/\r$//;
        next if $entry =~ /^\s*(?:#.*)?$/;

        if ($entry =~ /^\s*\[([^\]\s#]+)\]\s*(?:#.*)?$/) {
            my $name = $1;
            die "Duplicate UPS section on line $line\n" if $names{$name}++;
            $device = { name => $name };
            push @devices, $device;
            %seen = ();
            next;
        }
        die "Invalid UPS section on line $line\n" if $entry =~ /^\s*\[/;
        next unless $device;

        if ($entry !~ /^\s*(driver|port|desc)\s*=\s*(.*)$/) {
            die "Invalid UPS directive on line $line\n"
                if $entry =~ /^\s*(?:driver|port|desc)(?:\s|=|$)/;
            next;
        }
        my ($key, $raw) = ($1, $2);
        die "Duplicate UPS $key on line $line\n" if $seen{$key}++;
        $device->{$key} = _value($raw, $line);
    }

    return \@devices;
}

1;
