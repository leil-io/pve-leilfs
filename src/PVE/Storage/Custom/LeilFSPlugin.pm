package PVE::Storage::Custom::LeilFSPlugin;

# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# Proxmox VE storage plugin for LeilFS.
#
# A storage of type 'leilfs' is a LeilFS file system that every node mounts
# with leil-mount. Guest volumes, ISO images, templates, backups and snippets
# are plain files below the mount point, handled by the base plugin of
# Proxmox VE.

use strict;
use warnings;

use Cwd ();
use Digest::SHA ();
use File::Path ();
use Time::HiRes ();

use PVE::Cluster;
use PVE::INotify;
use PVE::JSONSchema;
use PVE::Network;
use PVE::ProcFSTools;
use PVE::Storage::Plugin;
use PVE::Tools ();

use base qw(PVE::Storage::Plugin);

use constant {
    # Storage API versions this plugin was written against. 12 is the version
    # of Proxmox VE 9.0, 17 the newest one at the time of writing.
    API_VERSION_MIN => 12,
    API_VERSION_MAX => 17,

    DEFAULT_PORT => 9421,

    LOCK_TIMEOUT => 30, # seconds to wait for another mount attempt on the same path
    UMOUNT_TIMEOUT => 10,
};

# The package variables below are only changed by the test suite.

# Seconds that leil-mount may run.
our $MOUNT_TIMEOUT = 20;

# Seconds to wait for the mount to show up in /proc/mounts after leil-mount exited.
our $MOUNT_WAIT = 10;

# Seconds to wait for the process of an earlier mount to exit, see
# wait_for_scope_exit().
our $SCOPE_WAIT = 5;

# The mount program is looked up in these places, in this order, and nowhere
# else. LeilFS clients before 5.10.0 have it as sfsmount, with the same
# arguments.
our @LEIL_MOUNT_PATHS = (
    '/usr/bin/leil-mount',
    '/usr/local/bin/leil-mount',
    '/usr/bin/sfsmount',
    '/usr/local/bin/sfsmount',
);

our $UMOUNT = '/bin/umount';

# systemd-run puts leil-mount into a unit of its own, see scope_command().
# The directory exists if systemd is the service manager of the system.
our $SYSTEMD_RUN = '/usr/bin/systemd-run';
our $SYSTEMCTL = '/usr/bin/systemctl';
our $SYSTEMD_RUNTIME_DIR = '/run/systemd/system';

# One file per storage that this node has mounted, holding the mount point.
# It lets the node unmount a storage after its definition is gone, see
# cleanup_stale_mounts(). /run is empty after a reboot, like the mount table.
our $STATE_DIR = '/run/pve-leilfs';

our $LOCK_DIR = '/run/lock';

# The file system type that a mount of leil-mount has in /proc/mounts. A mount
# of another type on the mount point of a storage is never used or unmounted.
our $MOUNT_FSTYPE_RE = qr/^fuse(?:\.|$)/;

# Never mount on or below these directories ...
my @PROTECTED_TREES = qw(
    /bin /boot /dev /etc /lib /lib32 /lib64 /libx32 /proc /root /run /sbin /sys /usr
);
# ... or exactly on these.
my @PROTECTED_DIRS = qw(
    /home /media /mnt /mnt/pve /opt /srv /tmp /var /var/lib /var/lib/vz /var/log /var/tmp
);

# Mount options that a storage must not have. leil-mount ignores the case of
# option names, so the names are compared in lower case. These options change
# the address or the type of the mount (which this plugin sets, and by which
# it finds the mount again), allow mounting over a directory that is not
# empty, keep leil-mount from going to the background, make it ask for a
# password on a terminal that it does not have, let it return before it has
# reached the master, or read more options, which nobody checked, from a file.
my %REFUSED_OPTIONS = map { $_ => 1 } qw(
    askpassword debug nonempty sfscfgfile sfsdebug sfsdelayedinit sfsmeta sfsmaster sfsport
    sfssubfolder fsname subtype
);

# The options of the list that start with 'sfs' are refused under any other
# prefix that ends in 'fs' too, should a client take them under one.
my $REFUSED_PREFIXED_RE = qr/^[a-z]*fs(?:cfgfile|debug|delayedinit|meta|master|port|subfolder)\z/;

sub option_is_refused {
    my ($name) = @_;

    $name = lc($name);
    return $REFUSED_OPTIONS{$name} || $name =~ $REFUSED_PREFIXED_RE ? 1 : 0;
}

# Regular expressions for the settings, without anchors. The same expressions
# are in www/leilfs-storage.js.
my $NAME_RE = '[A-Za-z0-9_][A-Za-z0-9_.+-]*'; # one path component, never '.', '..' or '-x'
my $PATH_RE = "(?:/$NAME_RE)+";
my $SUBFOLDER_RE = "(?:/|/?$NAME_RE(?:/$NAME_RE)*/?)";
my $OPTION_RE = '[A-Za-z][A-Za-z0-9_.-]*(?:=[A-Za-z0-9_.:/\@%+-]+)?';
# one part of a host name: as in DNS, and with '_', which host names in use have
my $HOST_LABEL_RE = '[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?';
my $HOST_NAME_RE = "$HOST_LABEL_RE(?:\\.$HOST_LABEL_RE)*";

my $MAX_PATH_LENGTH = 1024;
my $MAX_OPTIONS_LENGTH = 1024;

# Input checks
#
# The schema of the lfs* settings in properties() is loose on purpose: Proxmox
# VE drops a value that does not match its schema when it reads
# /etc/pve/storage.cfg, and a storage that silently lost its master, subfolder
# or options would be mounted from the wrong place or in the wrong way. So a
# value from the file always reaches this plugin, and the functions below
# decide. They run when a storage is added or changed (on_add_hook() and
# on_update_hook(), which refuse the request) and again right before a value
# is used (which keeps the storage from being mounted). 'path' has a schema
# of Proxmox VE that allows more than this plugin accepts, and is checked in
# the same two places.

# For error messages: a value from the outside, safe to print.
my sub printable {
    my ($value) = @_;

    $value = substr($value, 0, 100) . '...' if length($value) > 100;
    return $value =~ s/[^\x20-\x7e]/?/gr;
}

# Puts '***' in place of the password of the master wherever $text has it as
# the value of a mount option.
my sub mask_passwords {
    my ($text) = @_;

    # any option whose name ends like the two that leil-mount has for it
    return $text =~ s/\b([a-z]*(?:password|md5pass))([ \t]*=[ \t]*)[^,\s'"]*/$1$2***/gir;
}

# The same as printable() for the mount options, which can hold the password.
my sub printable_options {
    my ($value) = @_;

    return printable(mask_passwords($value));
}

# Takes the command of leil-mount out of an error of Proxmox VE.
#
# The command can have the password of the master among its options, so it
# must not end up in a task log or in the journal. 'errmsg' of run_command()
# keeps it out of the error of a command that failed. A command that did not
# finish in time, or could not be started, is named in full all the same, in
# more than one form.
my sub error_without_command {
    my ($err, $cmd) = @_;

    return "leil-mount did not finish within ${MOUNT_TIMEOUT}s" if $err =~ m/got timeout/;

    for my $form (PVE::Tools::cmd2string($cmd), join(' ', @$cmd)) {
        $err =~ s/\Q$form\E/leil-mount/g;
    }
    $err =~ s/^command '?leil-mount'? failed: /leil-mount failed: /;
    $err =~ s/ at \S+ line \d+\.?$//;

    return mask_passwords($err);
}

sub assert_valid_path {
    my ($path) = @_;

    die "no mount point (path) is set\n" if !defined($path) || $path eq '';
    die "mount point '" . printable($path) . "' is too long\n"
        if length($path) > $MAX_PATH_LENGTH;
    die "mount point '"
        . printable($path)
        . "' is not valid: use an absolute path without '.', '..', '//' or a trailing '/',"
        . " made of letters, digits and the characters _ . + -\n"
        if $path !~ m/^$PATH_RE\z/;

    for my $tree (@PROTECTED_TREES) {
        die "mount point '$path' is not allowed: it is a system directory\n"
            if $path eq $tree || index($path, "$tree/") == 0;
    }
    die "mount point '$path' is not allowed: it is a system directory\n"
        if grep { $path eq $_ } @PROTECTED_DIRS;

    return $path;
}

# An IPv4 or IPv6 address, or a host name. Other than in DNS, a host name can
# have '_': version 0.1 accepted such names, and resolvers do.
sub assert_valid_master {
    my ($master) = @_;

    my $valid =
        length($master) <= 253
        && $master =~ m/^[A-Za-z0-9._:-]+\z/
        && (
            $master =~ m/:/
            ? defined(PVE::JSONSchema::pve_verify_ipv6($master, 1))
            : $master =~ m/^$HOST_NAME_RE\z/
        );
    die "lfsmaster '" . printable($master) . "' is not a valid IP address or host name\n"
        if !$valid;

    return $master;
}

sub assert_valid_port {
    my ($port) = @_;

    die "lfsport '" . printable($port) . "' is not a port number from 1 to 65535\n"
        if $port !~ m/^[1-9][0-9]{0,4}\z/ || $port > 65535;

    return int($port);
}

sub assert_valid_subfolder {
    my ($subfolder) = @_;

    die "lfssubfolder '"
        . printable($subfolder)
        . "' is not valid: use a path without '.', '..' or '//', made of letters, digits and"
        . " the characters _ . + -\n"
        if length($subfolder) > $MAX_PATH_LENGTH || $subfolder !~ m/^$SUBFOLDER_RE\z/;

    return $subfolder;
}

# Returns the folder as leil-mount gets it: with a leading '/' and, except
# for '/' itself, without a trailing one. 'pve', '/pve' and 'pve/' are the
# same folder.
sub normalize_subfolder {
    my ($subfolder) = @_;

    assert_valid_subfolder($subfolder);

    return '/' if $subfolder eq '/';
    $subfolder =~ s!/\z!!;
    $subfolder = "/$subfolder" if $subfolder !~ m!^/!;

    return $subfolder;
}

# Returns the single options of 'lfsoptions', each of the form 'name' or
# 'name=value', whatever their names are.
#
# The options are separated by commas. Version 0.1 of this plugin passed the
# setting on as it was, so storages also have it with spaces around the
# commas, with spaces instead of commas, and with '-o' in front of an option:
# 'a=1, b=2', 'a=1 b=2' and '-o a=1 -o b=2' all are the options a=1 and b=2.
sub parse_options {
    my ($value) = @_;

    my $invalid = sub {
        die "lfsoptions '" . printable_options($value) . "' is not valid: $_[0]\n";
    };

    $invalid->("it is too long") if length($value) > $MAX_OPTIONS_LENGTH;
    $invalid->("it has a character that is not allowed") if $value =~ m/[^\x20-\x7e\t]/;

    my $list = $value =~ s/^[ \t]+|[ \t]+$//gr;
    $list =~ s/[ \t]*,[ \t]*/,/g;

    my @options;
    my $after_flag = 0;
    for my $word (split(/[ \t]+/, $list)) {
        if ($word eq '-o') {
            $invalid->("'-o' is not followed by an option") if $after_flag;
            $after_flag = 1;
            next;
        }
        $after_flag = 0;

        for my $option (split(/,/, $word, -1)) {
            $invalid->("it has an empty option") if $option eq '';
            $invalid->("'" . printable_options($option) . "' is not of the form 'name' or 'name=value'")
                if $option !~ m/^$OPTION_RE\z/;
            push @options, $option;
        }
    }
    $invalid->("'-o' is not followed by an option") if $after_flag;
    $invalid->("it has no option") if !@options;

    return @options;
}

# Like parse_options(), and dies if one of the options is refused.
sub assert_valid_options {
    my ($value) = @_;

    my @options = parse_options($value);

    for my $option (@options) {
        my ($name) = split(/=/, $option, 2);
        die "lfsoptions '"
            . printable_options($value)
            . "' is not valid: the mount option '$name' is not allowed (not allowed are "
            . join(', ', sort keys %REFUSED_OPTIONS)
            . ", in upper or lower case)\n"
            if option_is_refused($name);
    }

    return @options;
}

sub assert_valid_config {
    my ($scfg) = @_;

    assert_valid_path($scfg->{path});
    assert_valid_master($scfg->{lfsmaster}) if defined($scfg->{lfsmaster});
    assert_valid_port($scfg->{lfsport}) if defined($scfg->{lfsport});
    assert_valid_subfolder($scfg->{lfssubfolder}) if defined($scfg->{lfssubfolder});
    assert_valid_options($scfg->{lfsoptions}) if defined($scfg->{lfsoptions});

    return;
}

# leil-mount

sub find_leil_mount {
    for my $program (@LEIL_MOUNT_PATHS) {
        return $program if -f $program && -x _;
    }

    my $node = PVE::INotify::nodename();
    my @places = @LEIL_MOUNT_PATHS;
    my $last = pop @places;
    die "leil-mount is not installed on node '$node' (looked for "
        . join(', ', @places)
        . " and $last). Install the LeilFS client on every node that uses this storage.\n";
}

# Returns the command as a list of arguments. It is run without a shell, and
# no argument can start with '-' unless this function put it there.
#
#   leil-mount -H <master> -P <port> -S <subfolder> -o <option> ... <path>
sub mount_command {
    my ($scfg) = @_;

    my $path = assert_valid_path($scfg->{path});

    my @cmd = (find_leil_mount());

    push @cmd, '-H', assert_valid_master($scfg->{lfsmaster}) if defined($scfg->{lfsmaster});
    push @cmd, '-P', assert_valid_port($scfg->{lfsport} // DEFAULT_PORT);
    push @cmd, '-S', normalize_subfolder($scfg->{lfssubfolder})
        if defined($scfg->{lfssubfolder});
    if (defined($scfg->{lfsoptions})) {
        push @cmd, '-o', $_ for assert_valid_options($scfg->{lfsoptions});
    }

    push @cmd, $path;

    return \@cmd;
}

# The name of the systemd scope for the mount on $path, for example
# 'pve-leilfs-mnt-pve-leilfs.scope' for /mnt/pve/leilfs.
sub scope_unit_name {
    my ($path) = @_;

    my $name = $path =~ s!^/!!r;
    # unit names only allow letters, digits and : - _ . \
    $name =~ s{([^A-Za-z0-9_./])}{sprintf('\\x%02x', ord($1))}ge;
    $name =~ s!/!-!g;
    $name = Digest::SHA::sha1_hex($path) if length($name) > 200;

    return "pve-leilfs-$name.scope";
}

sub uses_systemd {
    return -d $SYSTEMD_RUNTIME_DIR && -x $SYSTEMD_RUN;
}

# Returns the arguments to put in front of the command of leil-mount.
#
# A mount of leil-mount is served by a process that keeps running. Started as
# it is, that process would belong to the service that happened to mount the
# storage, usually pvestatd, and systemd stops all processes of a service with
# it: 'systemctl restart pvestatd' would take the disks away from the running
# guests. So the process gets a scope unit of its own, as Proxmox VE does for
# the FUSE process of its ESXi storage. On shutdown, systemd stops the scope
# after the guests and before the network.
sub scope_command {
    my ($storeid, $path) = @_;

    return () if !uses_systemd();

    return (
        $SYSTEMD_RUN,
        '--quiet',
        '--collect',
        '--scope',
        '--unit=' . scope_unit_name($path),
        "--description=LeilFS mount of Proxmox VE storage '$storeid' on $path",
        '--property=After=network-online.target',
        '--property=Before=pve-guests.service pve-ha-lrm.service',
        '--',
    );
}

# Returns the state of a unit as systemd names it, 'inactive' also for a unit
# that it does not know, and undef if systemctl did not answer.
my sub unit_state {
    my ($unit) = @_;

    my $state;
    eval {
        PVE::Tools::run_command(
            [$SYSTEMCTL, 'show', '--property=ActiveState', '--value', $unit],
            timeout => 5,
            outfunc => sub { $state //= $_[0] },
            errfunc => sub { },
        );
    };
    return undef if $@ || !defined($state);

    return $state =~ s/\s//gr;
}

# Makes sure that systemd can start the scope for a mount on $path, which is
# not mounted at this point.
#
# When a LeilFS is unmounted, it is gone from the mount table at once, but its
# process, and with it its scope, takes a moment longer to exit. A mount right
# after an unmount would be refused by systemd, because the unit still exists.
# So wait for it. A scope that failed is cleared. A scope that keeps running
# is left alone and the mount is refused: after 'umount -l' (lazy), its process
# still serves the files that guests have open.
my sub wait_for_scope_exit {
    my ($path) = @_;

    return if !uses_systemd();

    my $unit = scope_unit_name($path);
    my $deadline = Time::HiRes::time() + $SCOPE_WAIT;

    while (1) {
        my $state = unit_state($unit) // return; # systemd-run reports what is wrong
        return if $state eq 'inactive' || $state eq '';

        if ($state eq 'failed') {
            eval {
                PVE::Tools::run_command(
                    [$SYSTEMCTL, 'reset-failed', $unit],
                    timeout => 5,
                    outfunc => sub { },
                    errfunc => sub { },
                );
            };
            return;
        }

        last if Time::HiRes::time() >= $deadline;
        Time::HiRes::usleep(250_000);
    }

    die "the process of an earlier mount is still running (systemd unit '$unit'). If nothing"
        . " uses that mount anymore, stop it with: systemctl stop '$unit'\n";
}

# Mount table

# Returns 1 if a LeilFS mount is on $path and 0 if nothing is mounted there.
# Dies if a file system of another type is mounted there.
sub leilfs_is_mounted {
    my ($path, $mountdata) = @_;

    $mountdata //= PVE::ProcFSTools::parse_proc_mounts();

    # the last entry of a mount point is the one that is visible
    my ($entry) = reverse grep { $_->[1] eq $path } $mountdata->@*;
    return 0 if !$entry;

    my $fstype = $entry->[2] // '';
    die "a file system of type '$fstype' is mounted on '$path', which is not a mount of"
        . " leil-mount - not touching it\n"
        if $fstype !~ $MOUNT_FSTYPE_RE;

    return 1;
}

my sub assert_mountable_directory {
    my ($storeid, $path) = @_;

    die "unable to activate storage '$storeid' - directory '$path' does not exist\n"
        if !-d $path;

    # /proc/mounts lists resolved paths. A mount on a path that resolves to
    # another one would never be found there and be mounted again and again.
    my $resolved = -l $path ? undef : Cwd::abs_path($path);
    die "unable to activate storage '$storeid' - '$path' is or contains a symbolic link, use"
        . " the real path as mount point\n"
        if !defined($resolved) || $resolved ne $path;

    return;
}

my sub wait_for_mount {
    my ($path, $seconds) = @_;

    my $deadline = Time::HiRes::time() + $seconds;
    while (1) {
        return 1 if leilfs_is_mounted($path);
        last if Time::HiRes::time() >= $deadline;
        Time::HiRes::usleep(250_000);
    }
    return 0;
}

# One lock per mount point for everything that mounts or unmounts on it.
my sub mount_lock_file {
    my ($path) = @_;

    return "$LOCK_DIR/pve-leilfs-" . Digest::SHA::sha1_hex($path) . ".lock";
}

# Mounts the storage unless it is mounted. The lock makes sure that two
# processes of this node, for example pvestatd and an API worker, cannot both
# find the path unmounted and both run leil-mount.
my sub leilfs_mount {
    my ($class, $storeid, $scfg) = @_;

    my $path = assert_valid_path($scfg->{path});

    PVE::Tools::lock_file(
        mount_lock_file($path),
        LOCK_TIMEOUT,
        sub {
            return if leilfs_is_mounted($path); # read again, now that we hold the lock

            PVE::JSONSchema::parse_storage_id($storeid);

            # name the storage for a setting that is not accepted, such as a
            # refused mount option of a storage that an earlier version added
            eval { assert_valid_config($scfg) };
            die "unable to mount storage '$storeid': $@" if $@;

            my $cmd = [scope_command($storeid, $path), mount_command($scfg)->@*];

            $class->config_aware_base_mkdir($scfg, $path);
            assert_mountable_directory($storeid, $path);

            eval { wait_for_scope_exit($path) };
            die "unable to mount storage '$storeid' on '$path': $@" if $@;

            my @output;
            my $collect = sub { push @output, $_[0] if $_[0] =~ m/\S/; };
            eval {
                PVE::Tools::run_command(
                    $cmd,
                    timeout => $MOUNT_TIMEOUT,
                    errmsg => 'leil-mount failed',
                    outfunc => $collect,
                    errfunc => $collect,
                );
            };
            my $err = $@;

            chomp $err;
            $err = error_without_command($err, $cmd) if $err;

            # Only the mount table tells whether the file system is there: a
            # program that goes on in the background can exit before it is.
            return if wait_for_mount($path, $err ? 0 : $MOUNT_WAIT);

            $err ||= "leil-mount exited without an error, but nothing is mounted on '$path'";
            # the last lines that leil-mount printed, should it repeat its options
            my @last = map { mask_passwords($_) } (@output > 3 ? @output[-3 .. -1] : @output);
            $err .= ' - ' . join(' / ', @last) if @last;
            die "unable to mount storage '$storeid' on '$path': $err\n";
        },
    );
    die $@ if $@;

    return;
}

# Unmounts $path if a LeilFS mount is on it. Returns whether it was mounted.
# Under the lock of the mount point, so that it cannot run into a mount that
# another process is making there.
sub leilfs_unmount {
    my ($path) = @_;

    assert_valid_path($path);

    my $unmounted = 0;
    PVE::Tools::lock_file(
        mount_lock_file($path),
        LOCK_TIMEOUT,
        sub {
            return if !leilfs_is_mounted($path);

            PVE::Tools::run_command(
                [$UMOUNT, $path],
                timeout => UMOUNT_TIMEOUT,
                errmsg => "unable to unmount '$path'",
                outfunc => sub { },
            );
            $unmounted = 1;
        },
    );
    die $@ if $@;

    return $unmounted;
}

# Records of the mounts of this node

my sub state_file {
    my ($storeid) = @_;

    PVE::JSONSchema::parse_storage_id($storeid); # dies unless it is safe as a file name
    return "$STATE_DIR/$storeid";
}

my sub read_state_file {
    my ($file) = @_;

    open(my $fh, '<', $file) or return undef;
    my $path = <$fh>;
    close($fh);

    return undef if !defined($path);
    chomp $path;
    return $path;
}

# Never fails: a problem with the record must not take the storage offline.
my sub note_mount {
    my ($storeid, $path) = @_;

    eval {
        my $file = state_file($storeid);
        return if (read_state_file($file) // '') eq $path;
        File::Path::make_path($STATE_DIR);
        PVE::Tools::file_set_contents($file, "$path\n");
    };
    warn "storage '$storeid': unable to record the mount on '$path' - $@" if $@;

    return;
}

my sub forget_mount {
    my ($storeid) = @_;

    my $file = eval { state_file($storeid) } // return;
    unlink($file) or $!{ENOENT} or warn "unable to remove '$file' - $!\n";

    return;
}

# Returns the mount points of all LeilFS storages in the storage configuration,
# without the one of $skip_storeid.
my sub configured_paths {
    my ($skip_storeid) = @_;

    my $ids = PVE::Storage::config()->{ids};

    my $paths = {};
    for my $storeid (keys $ids->%*) {
        next if defined($skip_storeid) && $storeid eq $skip_storeid;
        my $scfg = $ids->{$storeid} // next;
        next if ($scfg->{type} // '') ne type() || !defined($scfg->{path});
        $paths->{ $scfg->{path} } = $storeid;
    }

    return $paths;
}

=head3 cleanup_stale_mounts

    PVE::Storage::Custom::LeilFSPlugin::cleanup_stale_mounts($log);

Unmounts the LeilFS mounts of this node whose storage definition is gone, or
has another mount point by now. C<$log> is called with a message for every
such mount.

Proxmox VE tells a plugin that a storage gets removed on the one node that
handles the request, see C<on_delete_hook()>. The other nodes of a cluster run
this function from a timer. It only considers mounts that this plugin
recorded on this node, and it does nothing if the storage configuration cannot
be read or if this plugin is not the one that handles its type.

=cut

sub cleanup_stale_mounts {
    my ($log) = @_;

    $log //= sub { print "$_[0]\n" };

    return if !-d $STATE_DIR;

    PVE::Cluster::check_cfs_is_mounted();

    my $handler = PVE::Storage::Plugin->lookup(type());
    die "storage type '" . type() . "' is handled by '$handler'\n" if $handler ne __PACKAGE__;

    my $ids = PVE::Storage::config()->{ids};
    my $in_use = configured_paths();

    opendir(my $dh, $STATE_DIR) or die "unable to read '$STATE_DIR' - $!\n";
    my @storeids = sort grep { !m/^\./ } readdir($dh);
    closedir($dh);

    for my $storeid (@storeids) {
        next if !defined(PVE::JSONSchema::parse_storage_id($storeid, 1)); # not our file

        my $file = "$STATE_DIR/$storeid";
        my $path = read_state_file($file);

        if (!defined($path) || !eval { assert_valid_path($path) }) {
            unlink($file);
            next;
        }

        my $scfg = $ids->{$storeid};
        next if $scfg && ($scfg->{type} // '') eq type() && ($scfg->{path} // '') eq $path;

        if (my $other = $in_use->{$path}) {
            $log->("mount on '$path' of removed storage '$storeid' is used by '$other' now");
            unlink($file);
            next;
        }

        my $unmounted = eval { leilfs_unmount($path) };
        if (my $err = $@) {
            chomp $err;
            $log->("storage '$storeid' is gone, but its mount is still there - $err");
            next; # keep the record and try again the next time
        }
        $log->("unmounted '$path' of removed storage '$storeid'") if $unmounted;
        unlink($file);
    }

    return;
}

# Configuration

sub api {
    my $apiver = PVE::Storage->can('APIVER') ? PVE::Storage::APIVER() : API_VERSION_MAX;

    return API_VERSION_MAX if $apiver > API_VERSION_MAX;
    return API_VERSION_MIN if $apiver < API_VERSION_MIN;
    return $apiver;
}

sub type {
    return 'leilfs';
}

sub plugindata {
    my $content = {
        images => 1,
        rootdir => 1,
        vztmpl => 1,
        iso => 1,
        backup => 1,
        snippets => 1,
    };
    # the volume types of guests are content types since API version 17
    $content->{$_} = 1 for api() >= 17 ? qw(vm-vol vm-state ct-vol) : ();

    return {
        content => [$content, { images => 1, rootdir => 1 }],
        format => [{ raw => 1, qcow2 => 1, vmdk => 1 }, 'raw'],
        'sensitive-properties' => {},
        # Only used by the form that Proxmox VE generates itself for plugins
        # without one (API version 17), should www/leilfs-storage.js not be loaded.
        'advanced-properties' => { lfsoptions => 1 },
        meta => { 'display-name' => 'LeilFS' },
    };
}

# The string settings have no 'format' or 'pattern': what they accept is
# decided by the checks at the top of this file, see there for the reason.
sub properties {
    return {
        lfsmaster => {
            title => "Master",
            description => "IP address or host name of the LeilFS master server. Without it,"
                . " leil-mount uses its own default.",
            type => 'string',
        },
        lfsport => {
            title => "Master Port",
            description => "TCP port of the LeilFS master server for clients.",
            type => 'integer',
            minimum => 1,
            maximum => 65535,
            default => DEFAULT_PORT,
        },
        lfssubfolder => {
            title => "Subfolder",
            description => "Folder of the LeilFS file system to mount instead of its root,"
                . " for example '/pve'.",
            type => 'string',
        },
        lfsoptions => {
            title => "Mount Options",
            description => "Comma-separated list of options for leil-mount, each of the"
                . " form 'name' or 'name=value'. Every option is passed with its own '-o'."
                . " Not allowed are "
                . join(', ', sort keys %REFUSED_OPTIONS) . ".",
            type => 'string',
        },
    };
}

sub options {
    return {
        path => { optional => 1, fixed => 1 },
        lfsmaster => { optional => 1 },
        lfsport => { optional => 1 },
        lfssubfolder => { optional => 1, fixed => 1 },
        lfsoptions => { optional => 1 },
        nodes => { optional => 1 },
        shared => { optional => 1 },
        disable => { optional => 1 },
        content => { optional => 1 },
        'prune-backups' => { optional => 1 },
        'max-protected-backups' => { optional => 1 },
    };
}

# Called with $create set for a new storage and for every section read from
# /etc/pve/storage.cfg. It must not die for a section that the file has
# already, so the strict checks are in on_add_hook(), on_update_hook() and
# before mounting.
sub check_config {
    my ($class, $sectionId, $config, $create, $skipSchemaCheck) = @_;

    if ($create) {
        $config->{path} = "/mnt/pve/$sectionId" if !$config->{path};
        # LeilFS has the same contents on all nodes. Without 'shared', a live
        # migration would try to copy the disks to the target node.
        $config->{shared} = 1 if !defined($config->{shared});
    }

    return $class->SUPER::check_config($sectionId, $config, $create, $skipSchemaCheck);
}

# Storage implementation

# Runs on the node that handles the request, before the storage is written to
# the configuration. Dying here refuses the new storage with that message.
sub on_add_hook {
    my ($class, $storeid, $scfg, %param) = @_;

    assert_valid_config($scfg);

    my $node = PVE::INotify::nodename();
    my $used_here = !$scfg->{disable} && (!$scfg->{nodes} || $scfg->{nodes}->{$node});
    find_leil_mount() if $used_here;

    return;
}

# Runs before a change of a storage is written to the configuration, with the
# settings that change. Dying here refuses the change with that message.
# 'path' and 'lfssubfolder' cannot change. Settings that stay as they are, and
# were accepted by an earlier version, do not keep other settings from being
# changed.
sub on_update_hook {
    my ($class, $storeid, $update, %param) = @_;

    assert_valid_master($update->{lfsmaster}) if defined($update->{lfsmaster});
    assert_valid_port($update->{lfsport}) if defined($update->{lfsport});
    assert_valid_options($update->{lfsoptions}) if defined($update->{lfsoptions});

    return;
}

# Runs on the node that handles the request, with the storage configuration
# locked. Only a warning if the unmount fails, for example because a guest
# still uses a disk: the definition is removed anyway, and the timer of
# cleanup_stale_mounts() tries again.
sub on_delete_hook {
    my ($class, $storeid, $scfg) = @_;

    eval {
        my $path = assert_valid_path($scfg->{path});
        if (my $other = configured_paths($storeid)->{$path}) {
            warn "storage '$storeid': leaving '$path' mounted, storage '$other' uses it too\n";
        } else {
            leilfs_unmount($path);
        }
        forget_mount($storeid);
    };
    if (my $err = $@) {
        chomp $err;
        warn "storage '$storeid': mount not removed on node '"
            . PVE::INotify::nodename()
            . "' - $err\n";
    }

    return;
}

sub check_connection {
    my ($class, $storeid, $scfg) = @_;

    my $master = $scfg->{lfsmaster};
    return 1 if !defined($master); # leil-mount finds its default master itself

    my $port = $scfg->{lfsport} // DEFAULT_PORT;

    # activate_storage() reports a bad setting, with a better message than "not online"
    return 1 if !eval { assert_valid_master($master); assert_valid_port($port); 1 };

    return PVE::Network::tcp_ping($master, $port, 2);
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} //= PVE::ProcFSTools::parse_proc_mounts();

    return undef if !eval { leilfs_is_mounted($scfg->{path} // '', $cache->{mountdata}) };

    return $class->SUPER::status($storeid, $scfg, $cache);
}

# Said once per process and storage, not every few seconds.
my $warned = {};

# A storage can be mounted while its settings are not, or no longer, accepted:
# mounted by an earlier version of this plugin, or changed in storage.cfg by
# hand. Leave the mount to the guests that use it, and say what will happen.
my sub warn_about_settings {
    my ($storeid, $scfg) = @_;

    return if eval { assert_valid_config($scfg); 1 };

    chomp(my $err = $@);
    return if $warned->{$storeid}->{$err}++;

    warn "storage '$storeid': $err - the storage stays mounted, but this node cannot mount"
        . " it again, for example after a reboot, until the setting is corrected\n";

    return;
}

# pvestatd calls this every few seconds for every enabled storage, so the
# usual case, a storage that is mounted, only looks at the mount table and
# at the settings.
sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    my $path = assert_valid_path($scfg->{path});

    $cache->{mountdata} //= PVE::ProcFSTools::parse_proc_mounts();

    if (leilfs_is_mounted($path, $cache->{mountdata})) {
        warn_about_settings($storeid, $scfg);
    } else {
        leilfs_mount($class, $storeid, $scfg);
        $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts();
    }

    note_mount($storeid, $path);

    return $class->SUPER::activate_storage($storeid, $scfg, $cache);
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    leilfs_unmount($scfg->{path});
    forget_mount($storeid);
    delete $cache->{mountdata} if $cache;

    return;
}

# Notes and the protection of backups are files next to the backup, as for
# the directory based storage types of Proxmox VE. PVE::Storage::DirPlugin is
# loaded by PVE::Storage, which also loads this plugin.

# FIXME remove on the next APIAGE reset.
# Deprecated, use get_volume_attribute instead.
sub get_volume_notes {
    my $class = shift;
    return PVE::Storage::DirPlugin::get_volume_notes($class, @_);
}

# FIXME remove on the next APIAGE reset.
# Deprecated, use update_volume_attribute instead.
sub update_volume_notes {
    my $class = shift;
    return PVE::Storage::DirPlugin::update_volume_notes($class, @_);
}

sub get_volume_attribute {
    return PVE::Storage::DirPlugin::get_volume_attribute(@_);
}

sub update_volume_attribute {
    return PVE::Storage::DirPlugin::update_volume_attribute(@_);
}

1;
