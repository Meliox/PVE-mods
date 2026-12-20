package PVE::PVEMods::Manager;

# Enables, disables and configures pve-mods modules from the web interface.
#
# The module list and settings schema come from /usr/lib/pve-mods/meta/<mod>.json. State is the
# same INI files the pve-mods-configure wizard uses (/etc/pve-mods/pve-mods.conf and
# conf.d/<mod>.conf), edited in place so comments and unknown keys are preserved. Patching is
# never reimplemented: a detached job runs the existing apply-patches.sh / revert-patches.sh.

use strict;
use warnings;

use Fcntl qw(:flock);
use File::Path qw(make_path remove_tree);
use JSON::PP;
use POSIX qw(strftime);

# Proxmox daemons run with perl -T. Anything that comes from a file, readdir or an API parameter
# must be validated and untainted (the captured group) before it reaches a command or a file
# operation.
my $MOD_RE = qr/^([a-z][a-z0-9_]{0,63})$/;
my $PACKAGE_RE = qr/^([a-z0-9][a-z0-9+.\-]{0,99})$/;
my $JOB_RE = qr/^([0-9]{8}T[0-9]{6}-[0-9a-f]{8})$/;
my $PATH_RE = qr{^(/[A-Za-z0-9_.+\-/]*)$};

sub _untaint {
    my ($value, $re) = @_;
    return undef if !defined($value);
    return $value =~ $re ? $1 : undef;
}

sub _safe_path {
    my ($path) = @_;
    my $clean = _untaint($path, $PATH_RE);
    return undef if !defined($clean) || $clean =~ m{(?:^|/)\.\.(?:/|$)};
    return $clean;
}
my $KEY_RE = qr/^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$/;

# Actions a module may request after its settings were written (see pve-mods-job.sh).
my %KNOWN_HOOKS = map { $_ => 1 } qw(dmi-cache);

# Checks a setting may require before it is turned on (see pve-mods-job.sh for the same list).
my %KNOWN_CHECKS = map { $_ => 1 } qw(sensors);
my %CHECK_MESSAGES = (
    sensors => 'lm-sensors reports no sensors. Load the kernel sensor drivers (run sensors-detect), then try again.',
);

sub new {
    my ($class, %args) = @_;
    my $self = bless {
        main_conf => $args{main_conf} // '/etc/pve-mods/pve-mods.conf',
        confd_dir => $args{confd_dir} // '/etc/pve-mods/conf.d',
        meta_dir => $args{meta_dir} // '/usr/lib/pve-mods/meta',
        patches_dir => $args{patches_dir} // '/usr/lib/pve-mods/patches',
        job_dir => $args{job_dir} // '/var/lib/pve-mods/jobs',
        lock_file => $args{lock_file} // '/run/lock/pve-mods.lock',
        root => $args{root} // '/',
        # Returns true when a Debian package is installed.
        package_installed => $args{package_installed} // sub {
            my ($name) = @_;
            $name = _untaint($name, $PACKAGE_RE);
            return 0 if !defined($name);
            local $SIG{CHLD} = 'DEFAULT';
            open(my $err, '>&', \*STDERR) or return 0;
            open(STDERR, '>', '/dev/null');
            my $out;
            if (open(my $fh, '-|', 'dpkg-query', '-W', '-f', '${db:Status-Status}', $name)) {
                $out = <$fh>;
                close($fh);
            }
            open(STDERR, '>&', $err);
            return defined($out) && $out eq 'installed';
        },
        # 1 when `sensors -J` reports sensors, 0 when it reports none, undef when lm-sensors is not
        # installed yet (the job checks again right after installing it).
        sensors_present => $args{sensors_present} // sub {
            return undef if !grep { -x "$_/sensors" } qw(/usr/bin /bin /usr/sbin /sbin);
            local $SIG{CHLD} = 'DEFAULT';
            open(my $err, '>&', \*STDERR) or return undef;
            open(STDERR, '>', '/dev/null');
            my $text = '';
            if (open(my $fh, '-|', 'sensors', '-J')) {
                local $/;
                $text = <$fh> // '';
                close($fh);
            }
            open(STDERR, '>&', $err);
            $text =~ s/\s+//g;
            return $text ne '' && $text ne '{}' ? 1 : 0;
        },
        # Installed version of the pve-mods package, or undef when it is not installed as a package.
        package_version => $args{package_version} // sub {
            local $SIG{CHLD} = 'DEFAULT';
            open(my $err, '>&', \*STDERR) or return undef;
            open(STDERR, '>', '/dev/null');
            my $out;
            if (open(my $fh, '-|', 'dpkg-query', '-W', '-f', '${Version}', 'pve-mods')) {
                $out = <$fh>;
                close($fh);
            }
            open(STDERR, '>&', $err);
            return defined($out) && $out =~ /^([A-Za-z0-9.+~:\-]{1,100})$/ ? $1 : undef;
        },
        # Starts a prepared job directory; the default detaches it from this daemon.
        runner => $args{runner} // sub {
            my ($dir, $id) = @_;
            my @cmd = ('systemd-run', "--unit=pve-mods-job-$id", '--collect', '--quiet', '--no-block',
                '/usr/lib/pve-mods/pve-mods-job.sh', $dir);
            system(@cmd) == 0 or die "could not start the job: $?\n";
        },
    }, $class;
    return $self;
}

# ── INI helpers ──────────────────────────────────────────────────────────────────

sub _slurp {
    my ($file) = @_;
    open(my $fh, '<', $file) or return undef;
    local $/;
    my $text = <$fh>;
    close($fh);
    return $text;
}

# Parses INI text into { section => { key => value } }.
sub parse_ini {
    my ($text) = @_;
    my (%ini, $section);
    for my $line (split /\n/, $text // '') {
        next if $line =~ /^\s*(?:[#;].*)?$/;
        if ($line =~ /^\s*\[([^\]]+)\]\s*$/) {
            $section = $1;
            $ini{$section} //= {};
        } elsif (defined($section) && $line =~ /^\s*([^=\s]+)\s*=\s*(.*?)\s*$/) {
            $ini{$section}{$1} = $2;
        }
    }
    return \%ini;
}

# Returns INI text with the given { "section.key" => value } changes applied. Existing keys are
# replaced where they are, new keys are added to the end of their section, missing sections are
# appended. Comments and unrelated lines are preserved.
sub update_ini_text {
    my ($text, $changes, $order) = @_;
    my @lines = split /\n/, $text // '', -1;
    pop @lines if @lines && $lines[-1] eq '';

    my %seen;
    my @keys = grep { exists $changes->{$_} && !$seen{$_}++ } (@{ $order // [] }, sort keys %$changes);
    for my $full (@keys) {
        my ($section, $key) = split /\./, $full, 2;
        my $value = $changes->{$full};
        die "invalid value for $full\n" if $value =~ /[\r\n]/;

        my ($start, $end);
        for my $i (0 .. $#lines) {
            if ($lines[$i] =~ /^\s*\[([^\]]+)\]\s*$/) {
                if (defined($start) && !defined($end)) {
                    $end = $i;
                }
                $start = $i + 1 if $1 eq $section && !defined($start);
            }
        }
        $end //= scalar(@lines) if defined($start);

        if (defined($start)) {
            my $found;
            for my $i ($start .. $end - 1) {
                if ($lines[$i] =~ /^(\s*)\Q$key\E(\s*)=/) {
                    $lines[$i] = "$key=$value";
                    $found = 1;
                    last;
                }
            }
            if (!$found) {
                my $at = $end;
                $at-- while $at > $start && $lines[$at - 1] =~ /^\s*$/;
                splice(@lines, $at, 0, "$key=$value");
            }
        } else {
            push @lines, '' if @lines && $lines[-1] ne '';
            push @lines, "[$section]", "$key=$value";
        }
    }
    return join("\n", @lines) . "\n";
}

# ── metadata and state ───────────────────────────────────────────────────────────

sub load_meta {
    my ($self) = @_;
    return $self->{meta} if $self->{meta};

    my %meta;
    if (opendir(my $dh, $self->{meta_dir})) {
        for my $file (sort grep { /\.json$/ } readdir($dh)) {
            my $text = _slurp("$self->{meta_dir}/$file");
            my $data = eval { JSON::PP->new->decode($text // '') };
            next if !$data || ref($data) ne 'HASH';
            my $id = $data->{id};
            next if !defined($id) || $id !~ $MOD_RE || "$id.json" ne $file;
            next if !defined($data->{title}) || !defined($data->{description});
            $meta{$id} = $data;
        }
        closedir($dh);
    }
    return $self->{meta} = \%meta;
}

sub main_ini {
    my ($self) = @_;
    return parse_ini(_slurp($self->{main_conf}));
}

sub mod_ini {
    my ($self, $mod) = @_;
    return parse_ini(_slurp("$self->{confd_dir}/$mod.conf"));
}

sub _flag {
    my ($self, $mod) = @_;
    my $value = $self->main_ini->{modules}{$mod};
    return defined($value) && $value =~ /^[12]$/ ? int($value) : 0;
}

# Current value of a setting: file value, else default.
sub _setting_value {
    my ($ini, $setting) = @_;
    my ($section, $key) = split /\./, $setting->{key}, 2;
    my $value = $ini->{$section}{$key};
    $value = $setting->{default} if !defined($value);
    $value = '' if !defined($value);
    return $setting->{type} eq 'integer' && $value =~ /^-?\d+$/ ? $value + 0 : "$value";
}

# Active patches of a module: manifest entries whose condition holds in its conf.d file.
sub active_patches {
    my ($self, $mod, $ini) = @_;
    my $dir = "$self->{patches_dir}/$mod";
    my $manifest = _slurp("$dir/patches.list");
    return () if !defined($manifest);

    $ini //= $self->mod_ini($mod);
    my @patches;
    for my $line (split /\n/, $manifest) {
        $line =~ s/#.*//;
        $line =~ s/^\s+|\s+$//g;
        next if $line eq '';
        my ($file, $condition) = split /\s+/, $line, 2;
        if (defined($condition) && $condition =~ /^([^.\s=]+)\.([^=\s]+)=(.*)$/) {
            my $actual = $ini->{$1}{$2};
            next if !defined($actual) || $actual ne $3;
        }
        push @patches, "$dir/$file";
    }
    return @patches;
}

sub _patch_dry_run {
    my ($self, $patch, $reverse) = @_;
    # Daemon workers may ignore SIGCHLD, which would make waitpid report failure.
    local $SIG{CHLD} = 'DEFAULT';
    my ($file, $dir) = (_safe_path($patch), _safe_path($self->{root}));
    return 0 if !defined($file) || !defined($dir);
    my @cmd = ('patch', ($reverse ? '-R' : ()), '-p1', '-F0', '-f', '--dry-run', '-s', '-d', $dir);
    open(my $in, '<', $file) or return 0;
    my $pid = fork();
    return 0 if !defined($pid);
    if (!$pid) {
        open(STDIN, '<&', $in);
        open(STDOUT, '>', '/dev/null');
        open(STDERR, '>', '/dev/null');
        exec(@cmd) or exit(127);
    }
    waitpid($pid, 0);
    close($in);
    return $? == 0;
}

# Classifies the active patches of a module the way apply-patches.sh does: each patch is already
# applied (it reverses cleanly), appliable (it applies cleanly), or failing (neither, for example
# after an incompatible Proxmox VE update). $ini optionally replaces the module's configuration to
# evaluate conditional patches of a pending change.
#   state: applied (all present), not_applied (none, all appliable), partial, or unknown (some fail)
#   failing: names of the patches that neither apply nor reverse
sub patch_report {
    my ($self, $mod, $ini) = @_;
    my @patches = $self->active_patches($mod, $ini);
    return { state => 'not_applied', failing => [] } if !@patches;
    my ($applied, $clean, @failing) = (0, 0);
    for my $patch (@patches) {
        if ($self->_patch_dry_run($patch, 1)) {
            $applied++;
        } elsif ($self->_patch_dry_run($patch, 0)) {
            $clean++;
        } else {
            my ($name) = $patch =~ m{([^/]+)$};
            push @failing, $name;
        }
    }
    my $state = @failing ? 'unknown'
        : $applied == @patches ? 'applied'
        : $clean == @patches ? 'not_applied'
        : 'partial';
    return { state => $state, failing => \@failing };
}

sub patch_state {
    my ($self, $mod) = @_;
    return $self->patch_report($mod)->{state};
}

sub _packages_for {
    my ($self, $list) = @_;
    return map { { name => $_, installed => ($self->{package_installed}->($_) ? JSON::PP::true : JSON::PP::false) } }
        grep { $_ =~ $PACKAGE_RE } @{ $list // [] };
}

sub list_mods {
    my ($self) = @_;
    my $meta = $self->load_meta;
    my @mods;
    my $main = $self->main_ini;
    for my $id (sort { lc($meta->{$a}{title}) cmp lc($meta->{$b}{title}) || $a cmp $b } keys %$meta) {
        my $m = $meta->{$id};
        my $ini = $self->mod_ini($id);
        my $flag = $self->_flag($id);
        $flag = 1 if $m->{locked};
        my $report = $self->patch_report($id);
        my @settings = map {
            my %s = %$_;
            $s{value} = _setting_value(($_->{file} // '') eq 'main' ? $main : $ini, $_);
            \%s;
        } grep { !$_->{derived} } @{ $m->{settings} // [] };
        push @mods, {
            id => $id,
            title => $m->{title},
            description => $m->{description},
            enabled => $flag ? JSON::PP::true : JSON::PP::false,
            # Flag 2 is set by apply-patches.sh when a patch stopped fitting; a failing patch is
            # also detected directly, for example before the trigger has run.
            incompatible => ($flag == 2 || $report->{state} eq 'unknown') ? JSON::PP::true : JSON::PP::false,
            blocked => $report->{failing},
            locked => $m->{locked} ? JSON::PP::true : JSON::PP::false,
            root_only => $m->{root_only} ? JSON::PP::true : JSON::PP::false,
            enabled_from_settings => $m->{enabled_from} ? JSON::PP::true : JSON::PP::false,
            state => $report->{state},
            restarts => $m->{restarts} // [],
            notes => $m->{notes} // '',
            packages => [ $self->_packages_for($m->{requires}{packages}) ],
            settings => \@settings,
        };
    }
    return \@mods;
}

# ── authorization ────────────────────────────────────────────────────────────────

# root@pam may change everything. Members of the oidc_console_access upgrade/shell groups
# (already root-equivalent) may change modules that are not root_only if they also hold Sys.Modify
# on the node. $groups is the user's { group => 1 } map from user.cfg.
sub can_modify {
    my ($self, $user, $mod, $has_sys_modify, $groups) = @_;
    return 1 if $user eq 'root@pam';
    $mod = _untaint($mod, $MOD_RE) // return 0;
    my $m = $self->load_meta->{$mod} or return 0;
    return 0 if $m->{root_only} || !$has_sys_modify;

    my $access = $self->mod_ini('oidc_console_access')->{access} // {};
    return 0 if !%$access || $self->_flag('oidc_console_access') != 1;
    my @allowed;
    for my $feature (qw(upgrade shell)) {
        push @allowed, split(/[\s,]+/, $access->{"${feature}_groups"} // '')
            if ($access->{$feature} // '') eq '1';
    }
    return scalar(grep { $groups->{$_} } @allowed) ? 1 : 0;
}

# ── validation ───────────────────────────────────────────────────────────────────

sub _flat_settings {
    my ($m) = @_;
    return { map { $_->{key} => $_ } @{ $m->{settings} // [] } };
}

# Validates user supplied { "section.key" => value } against the module's schema and returns the
# normalized values. Unknown keys and out-of-range values are rejected.
sub validate_settings {
    my ($self, $mod, $values) = @_;
    $mod = _untaint($mod, $MOD_RE) // die "unknown module\n";
    my $m = $self->load_meta->{$mod} or die "unknown module '$mod'\n";
    my $schema = _flat_settings($m);
    my %clean;
    for my $key (sort keys %{ $values // {} }) {
        my $s = $schema->{$key};
        die "unknown setting '$key'\n" if !$s || $s->{derived};
        my $v = $values->{$key};
        die "invalid value for '$key'\n" if !defined($v) || ref($v) && !JSON::PP::is_bool($v);
        $v = $v ? 1 : 0 if JSON::PP::is_bool($v);
        $v = "$v";
        die "invalid value for '$key'\n" if $v =~ /[\x00-\x1f\x7f]/;

        if ($s->{type} eq 'boolean') {
            die "'$key' must be 0 or 1\n" if $v !~ /^[01]$/;
        } elsif ($s->{type} eq 'integer') {
            die "'$key' must be a whole number\n" if $v !~ /^-?\d{1,10}$/;
            die "'$key' must be at least $s->{min}\n" if defined($s->{min}) && $v < $s->{min};
            die "'$key' must be at most $s->{max}\n" if defined($s->{max}) && $v > $s->{max};
            $v = $v + 0;
        } elsif ($s->{type} eq 'enum') {
            die "'$key' must be one of: " . join(', ', @{ $s->{values} }) . "\n"
                if !grep { "$_" eq $v } @{ $s->{values} };
        } elsif ($s->{type} eq 'string') {
            die "'$key' is too long\n" if length($v) > ($s->{max_length} // 255);
            die "'$key' has an invalid format\n" if defined($s->{pattern}) && $v !~ /^(?:$s->{pattern})$/;
        } else {
            die "unsupported setting type for '$key'\n";
        }
        $clean{$key} = $v;
    }
    return \%clean;
}

# ── planning and applying ────────────────────────────────────────────────────────

# Works out everything an apply would do without changing anything.
sub plan {
    my ($self, $mod, $enabled, $settings, $retry) = @_;
    $mod = _untaint($mod, $MOD_RE) // die "unknown module\n";
    my $m = $self->load_meta->{$mod} or die "unknown module '$mod'\n";

    my $values = $self->validate_settings($mod, $settings);
    my $ini = $self->mod_ini($mod);
    my $main_ini = $self->main_ini;
    my $schema = _flat_settings($m);
    my $in_main = sub { ($schema->{ $_[0] }{file} // '') eq 'main' };

    # Effective values after the change, used for derived settings and conditions.
    my %effective;
    for my $key (keys %$schema) {
        next if $schema->{$key}{derived};
        $effective{$key} = exists $values->{$key} ? $values->{$key}
            : _setting_value($in_main->($key) ? $main_ini : $ini, $schema->{$key});
    }

    for my $rule (@{ $m->{constraints} // [] }) {
        my ($a, $b) = @effective{ $rule->{key}, $rule->{other} };
        next if !defined($a) || !defined($b);
        die(($rule->{message} // "invalid combination of $rule->{key} and $rule->{other}") . "\n")
            if $rule->{op} eq 'le' && $a > $b;
    }

    my %conf_changes = %$values;
    # Settings that live in the main configuration file instead of the module's own.
    my %main_changes = map { $_ => delete $conf_changes{$_} } grep { $in_main->($_) } keys %conf_changes;
    for my $s (grep { $_->{derived} } values %$schema) {
        my $from = $effective{ $s->{from} };
        $conf_changes{ $s->{key} } = defined($from) && $from ne '' ? 1 : 0;
    }

    if ($m->{enabled_from}) {
        $enabled = (grep { $conf_changes{$_} } @{ $m->{enabled_from} }) ? 1 : 0;
    }
    my $was_enabled = $self->_flag($mod) ? 1 : 0;
    $enabled = $enabled ? 1 : 0;
    # A locked module cannot be switched; only its settings can change.
    ($enabled, $was_enabled) = (1, 1) if $m->{locked};

    my %packages;
    if ($enabled) {
        $packages{$_} = 1 for @{ $m->{requires}{packages} // [] };
        for my $key (keys %$schema) {
            my $s = $schema->{$key};
            next if !$s->{requires_packages} || $s->{derived};
            next if !defined($effective{$key}) || !$effective{$key} || $effective{$key} eq '0';
            # A sub-feature only counts while the feature it belongs to is on.
            my $parent = $s->{depends};
            next if defined($parent) && (!$effective{$parent} || $effective{$parent} eq '0');
            $packages{$_} = 1 for @{ $s->{requires_packages} };
        }
    }
    for my $name (keys %packages) {
        die "invalid package name in module metadata\n" if $name !~ $PACKAGE_RE;
    }
    my @missing = sort grep { !$self->{package_installed}->($_) } keys %packages;

    # Checks of features that are being turned on. Sensors are only probed when lm-sensors is
    # already installed; otherwise the job checks right after installing it.
    my (@checks, @problems);
    if ($enabled) {
        for my $key (sort keys %$values) {
            my $s = $schema->{$key};
            next if !$s || !$s->{requires_checks} || !$values->{$key} || $values->{$key} eq '0';
            for my $check (@{ $s->{requires_checks} }) {
                next if !$KNOWN_CHECKS{$check};
                push @checks, $check;
                my $found = $check eq 'sensors' ? $self->{sensors_present}->() : undef;
                push @problems, $CHECK_MESSAGES{$check} if defined($found) && !$found;
            }
        }
    }

    my @hooks;
    for my $hook (@{ $m->{hooks} // [] }) {
        next if !$KNOWN_HOOKS{ $hook->{name} // '' };
        my ($section, $key) = split /\./, $hook->{when_key}, 2;
        my $actual = $conf_changes{ $hook->{when_key} };
        $actual = $ini->{$section}{$key} if !defined($actual);
        push @hooks, $hook->{name} if defined($actual) && $actual eq $hook->{when_value};
    }

    my $action;
    if ($m->{locked}) {
        $action = (%conf_changes || %main_changes) ? 'configure' : 'none';
    } elsif ($enabled && !$was_enabled) {
        $action = 'apply';
    } elsif (!$enabled && $was_enabled) {
        $action = 'revert';
    } elsif ($enabled && %conf_changes) {
        $action = 'reapply';
    } elsif ($enabled) {
        # Retry: apply an enabled module whose patches are missing or were flagged incompatible.
        my $needs = $self->_flag($mod) == 2 || $self->patch_report($mod)->{state} ne 'applied';
        $action = $retry && $needs ? 'apply' : 'none';
    } else {
        $action = %conf_changes ? 'configure' : 'none';
    }

    # Patches that would not apply, found before anything is changed. The configuration is
    # evaluated as it will be after the change.
    my @blocked;
    if ($action eq 'apply' || $action eq 'reapply') {
        my %merged = map { $_ => { %{ $ini->{$_} } } } keys %$ini;
        for my $full (keys %conf_changes) {
            my ($section, $key) = split /\./, $full, 2;
            $merged{$section}{$key} = $conf_changes{$full};
        }
        @blocked = @{ $self->patch_report($mod, \%merged)->{failing} };
    }

    return {
        mod => $mod,
        action => $action,
        enabled => $enabled,
        conf_changes => \%conf_changes,
        main_changes => \%main_changes,
        packages => \@missing,
        hooks => \@hooks,
        checks => [ do { my %seen; grep { !$seen{$_}++ } @checks } ],
        problems => \@problems,
        incompatible => \@blocked,
        restarts => $m->{restarts} // [],
    };
}

sub version {
    my ($self) = @_;
    return $self->{package_version}->();
}

sub _write_file {
    my ($self, $file, $text) = @_;
    my ($dir) = $file =~ m{^(.*)/[^/]+$};
    make_path($dir) if defined($dir) && !-d $dir;
    my $tmp = "$file.pve-mods-new.$$";
    open(my $fh, '>', $tmp) or die "cannot write $file: $!\n";
    print $fh $text;
    close($fh) or die "cannot write $file: $!\n";
    chmod(0644, $tmp);
    rename($tmp, $file) or die "cannot replace $file: $!\n";
    return;
}

# Forked daemon workers share the state of rand(), so ask the kernel.
sub _random_hex {
    open(my $fh, '<:raw', '/dev/urandom') or die "cannot read /dev/urandom: $!\n";
    read($fh, my $bytes, 4) == 4 or die "cannot read random data\n";
    close($fh);
    return unpack('H8', $bytes);
}

sub _lock {
    my ($self) = @_;
    my ($dir) = $self->{lock_file} =~ m{^(.*)/[^/]+$};
    make_path($dir) if defined($dir) && !-d $dir;
    open(my $fh, '>>', $self->{lock_file}) or die "cannot open the lock file: $!\n";
    flock($fh, LOCK_EX | LOCK_NB) or die "another pve-mods change is in progress\n";
    return $fh;
}

# Plans and starts a change. Returns { job => <id> } or, for a dry run, { plan => ... }.
sub apply {
    my ($self, %args) = @_;
    my ($mod, $enabled) = @args{qw(mod enabled)};
    $mod = _untaint($mod, $MOD_RE) // die "unknown module\n";
    my $m = $self->load_meta->{$mod} or die "unknown module\n";
    $enabled = $self->_flag($mod) ? 1 : 0 if !defined($enabled);
    my $plan = $self->plan($mod, $enabled, $args{settings} // {}, $args{retry});
    return { plan => $plan } if $args{dry_run};

    die "nothing to change\n" if $plan->{action} eq 'none';
    die join(' ', @{ $plan->{problems} }) . " Nothing was changed.\n" if @{ $plan->{problems} };
    die "this module does not apply to this Proxmox VE version (" . join(', ', @{ $plan->{incompatible} })
        . "); nothing was changed\n" if @{ $plan->{incompatible} };
    die "missing packages must be confirmed before they are installed: "
        . join(', ', @{ $plan->{packages} }) . "\n"
        if @{ $plan->{packages} } && !$args{install_packages};

    my $lock = $self->_lock;
    die "another pve-mods change is still running\n" if $self->_busy;
    my $id = strftime('%Y%m%dT%H%M%S', localtime) . '-' . _random_hex();
    my $dir = "$self->{job_dir}/$id";
    make_path($dir, { mode => 0700 });

    my %main_changes = %{ $plan->{main_changes} };
    $main_changes{"modules.$mod"} = $plan->{enabled} if !$m->{locked};
    my @main_order = ("modules.$mod", map { $_->{key} } grep { ($_->{file} // '') eq 'main' } @{ $m->{settings} // [] });
    my $main_text = update_ini_text(_slurp($self->{main_conf}) // '', \%main_changes, \@main_order);
    my @order = map { $_->{key} } @{ $m->{settings} // [] };
    my $mod_text = update_ini_text(_slurp("$self->{confd_dir}/$mod.conf") // '', $plan->{conf_changes}, \@order);
    $self->_write_file("$dir/new-main.conf", $main_text);
    $self->_write_file("$dir/new-mod.conf", $mod_text);

    my $env = join('', map { "$_\n" } (
        "MOD=$mod",
        "ACTION=$plan->{action}",
        'PACKAGES=' . join(' ', @{ $plan->{packages} }),
        'HOOKS=' . join(' ', @{ $plan->{hooks} }),
        'CHECKS=' . join(' ', @{ $plan->{checks} }),
        'WAS_ENABLED=' . ($self->_flag($mod) ? 1 : 0),
    ));
    $self->_write_file("$dir/job.env", $env);
    $self->_write_file("$dir/status", "queued\n");
    $self->_write_file("$dir/log", '');

    $self->_prune_jobs;
    close($lock);
    $self->{runner}->($dir, $id);
    return { job => $id, plan => $plan };
}

# True while a recent job is queued or running (jobs older than an hour count as stale).
sub _busy {
    my ($self) = @_;
    opendir(my $dh, $self->{job_dir}) or return 0;
    my @jobs = map { _untaint($_, $JOB_RE) // () } readdir($dh);
    closedir($dh);
    for my $id (@jobs) {
        my $status = _slurp("$self->{job_dir}/$id/status") // '';
        $status =~ s/\s+$//;
        next if $status ne 'queued' && $status ne 'running';
        my $age = time() - ((stat("$self->{job_dir}/$id/status"))[9] // 0);
        return 1 if $age < 3600;
    }
    return 0;
}

sub _prune_jobs {
    my ($self) = @_;
    opendir(my $dh, $self->{job_dir}) or return;
    my @jobs = sort map { _untaint($_, $JOB_RE) // () } readdir($dh);
    closedir($dh);
    my @old = @jobs > 20 ? @jobs[ 0 .. $#jobs - 20 ] : ();
    remove_tree("$self->{job_dir}/$_") for @old;
    return;
}

sub job_status {
    my ($self, $id) = @_;
    $id = _untaint($id, $JOB_RE) // die "invalid job id\n";
    my $dir = "$self->{job_dir}/$id";
    die "unknown job\n" if !-d $dir;
    my $status = _slurp("$dir/status") // 'unknown';
    $status =~ s/\s+$//;
    my $log = _slurp("$dir/log") // '';
    my @lines = split /\n/, $log;
    @lines = @lines[ -200 .. -1 ] if @lines > 200;
    my %env = map { /^([A-Z_]+)=(.*)$/ ? ($1 => $2) : () } split /\n/, (_slurp("$dir/job.env") // '');
    return { id => $id, status => $status, mod => $env{MOD}, action => $env{ACTION}, log => join("\n", @lines) };
}

1;
