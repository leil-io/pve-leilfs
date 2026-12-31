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
use Errno ();
use Fcntl qw(LOCK_EX LOCK_NB);
use File::Basename ();
use File::Path ();
use IO::Select ();
use POSIX ();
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
    TOOL_TIMEOUT => 20, # seconds a command of the leil tool may run
    QUOTA_TIMEOUT => 5, # ... and the one that pvestatd waits for
    PROBE_TIMEOUT => 2, # seconds to wait for an answer of the mount

    CACHE_PERCENTAGE => 10, # of the memory of the node, see default_cache_limit()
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

# The tool for goals, trash times, quotas and snapshots, looked up like the
# mount program.
our @LEIL_TOOL_PATHS = (
    '/usr/bin/leil',
    '/usr/local/bin/leil',
);

our $UMOUNT = '/bin/umount';

# The password of a storage is kept here, as for the other storage types of
# Proxmox VE: on the cluster file system, readable by root only.
our $CRED_DIR = '/etc/pve/priv/storage';

# Seconds for which the quota of a folder is remembered, see status().
our $QUOTA_CACHE_TIME = 60;

# Seconds before something that failed in the background is tried again:
# setting goals, and mounting again over a mount whose process is gone.
our $RETRY_INTERVAL = 60;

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

# Never mount on or below these directories. /var/lib/lxcfs is a FUSE mount that
# containers need. As the mount point of a storage, it would be taken for the
# mount of this storage, and unmounted with it.
my @PROTECTED_TREES = qw(
    /bin /boot /dev /etc /lib /lib32 /lib64 /libx32 /proc /root /run /sbin /sys /usr
    /var/lib/lxcfs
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
my $REFUSED_PREFIXED_RE =
    qr/^[a-z]*fs(?:askpassword|cfgfile|debug|delayedinit|meta|master|port|subfolder)\z/;

sub option_is_refused {
    my ($name) = @_;

    $name = lc($name);
    return $REFUSED_OPTIONS{$name} || $name =~ $REFUSED_PREFIXED_RE ? 1 : 0;
}

# Options that are only for lines of /etc/fstab. mount(8) and systemd read
# them there and keep them from the program that mounts. leil-mount does not
# know them and does not mount with them, so a storage that has one goes
# offline with the next mount, long after somebody has set the option. All
# options whose name starts with 'x-' are of this kind too.
my %FSTAB_OPTIONS = map { $_ => 1 } qw(
    _netdev auto bg comment defaults fail fg group noauto nofail nouser owner user users
);

sub option_is_for_fstab {
    my ($name) = @_;

    $name = lc($name);
    return $FSTAB_OPTIONS{$name} || $name =~ m/^x-/ ? 1 : 0;
}

# These options carry the password of the master: 'sfspassword' and
# 'sfsmd5pass', under any prefix that ends in 'fs' or without one. Not every
# option whose name ends that way does: 'sfsdonotrememberpassword' is a switch.
my $PASSWORD_OPTION_RE = qr/^(?:[a-z]*fs)?(?:password|md5pass)\z/;

# Regular expressions for the settings, without anchors. The same expressions
# are in www/leilfs-storage.js.
my $NAME_RE = '[A-Za-z0-9_][A-Za-z0-9_.+-]*'; # one path component, never '.', '..' or '-x'
my $PATH_RE = "(?:/$NAME_RE)+";
my $SUBFOLDER_RE = "(?:/|/?$NAME_RE(?:/$NAME_RE)*/?)";
my $OPTION_RE = '[A-Za-z][A-Za-z0-9_.-]*(?:=[A-Za-z0-9_.:/\@%+-]+)?';
# one part of a host name: as in DNS, and with '_', which host names in use have
my $HOST_LABEL_RE = '[A-Za-z0-9_](?:[A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?';
my $HOST_NAME_RE = "$HOST_LABEL_RE(?:\\.$HOST_LABEL_RE)*";

# A password goes into a file of options for leil-mount, one option per line.
# Left out are the characters that could end the option or the line there, or
# that such a file may treat in a special way: spaces, ',', '#', quotes and '\'.
my $PASSWORD_RE = '[\x21\x24-\x26\x28-\x2b\x2d-\x5b\x5d-\x7e]{1,256}';

# The name of a goal, as LeilFS defines it.
my $GOAL_NAME_RE = '[A-Za-z0-9_]{1,32}';
# What a goal can be set for apart from 'default': the directories of the
# content types. Volumes of containers are in the directory of 'images'.
my @GOAL_KEYS = qw(default images iso vztmpl backup snippets import);

# The name of a snapshot, as Proxmox VE defines it for its guests.
my $SNAPSHOT_NAME_RE = '[A-Za-z][A-Za-z0-9_-]{1,39}';

my $MAX_TRASHTIME = 4294967295;

# The content types whose volumes are images of guests, in the directory of 'images'.
my %GUEST_VTYPE = map { $_ => 1 } qw(images rootdir vm-vol ct-vol vm-state);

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

    # the two options that leil-mount has for it, under any prefix that ends in 'fs'
    return $text =~ s/\b((?:[a-z]*fs)?(?:password|md5pass))([ \t]*=[ \t]*)[^,\s'"]*/$1$2***/gir;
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
            $invalid->(
                "'" . printable_options($option) . "' is not of the form 'name' or 'name=value'")
                if $option !~ m/^$OPTION_RE\z/ && lc($option) ne '_netdev';
            push @options, $option;
        }
    }
    $invalid->("'-o' is not followed by an option") if $after_flag;
    $invalid->("it has no option") if !@options;

    return @options;
}

# Like parse_options(), and dies if one of the options is refused, or is one
# that leil-mount cannot know.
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

        die "lfsoptions '"
            . printable_options($value)
            . "' is not valid: '$name' is an option for /etc/fstab, which leil-mount does not know."
            . " Leave it out: Proxmox VE mounts the storage by itself, and a node also starts"
            . " without it\n"
            if option_is_for_fstab($name);
    }

    return @options;
}

sub assert_valid_password {
    my ($password) = @_;

    # never repeat the value
    die "the password is not valid: use 1 to 256 letters, digits and punctuation characters,"
        . " without spaces and without the characters , # \" ' \\\n"
        if $password !~ m/^$PASSWORD_RE\z/;

    return $password;
}

# Returns the goals of 'lfsgoal' as a hash from 'default' or a content type to
# the name of the goal. The setting is one name, which is the default, or a
# list such as 'default=2,backup=ec_4_2'.
sub parse_goals {
    my ($value) = @_;

    my $invalid = sub {
        die "lfsgoal '" . printable($value) . "' is not valid: $_[0]\n";
    };

    $invalid->("it is too long") if length($value) > $MAX_OPTIONS_LENGTH;

    my $goals = {};
    for my $part (split(/,/, $value, -1)) {
        my ($key, $name) = $part =~ m/=/ ? split(/=/, $part, 2) : ('default', $part);

        $invalid->("it has an empty part") if $part eq '';
        $invalid->(
            "'" . printable($key) . "' is not 'default' or one of the content types "
                . join(', ', @GOAL_KEYS[1 .. $#GOAL_KEYS]))
            if !grep { $key eq $_ } @GOAL_KEYS;
        $invalid->("'" . printable($name) . "' is not the name of a goal (up to 32 letters,"
                . " digits and '_')")
            if $name !~ m/^$GOAL_NAME_RE\z/;
        $invalid->("it sets the goal for '$key' twice") if exists($goals->{$key});

        $goals->{$key} = $name;
    }
    $invalid->("it has no goal") if !%$goals;

    return $goals;
}

sub assert_valid_trashtime {
    my ($seconds) = @_;

    die "lfstrashtime '" . printable($seconds) . "' is not a number of seconds from 0 to"
        . " $MAX_TRASHTIME\n"
        if $seconds !~ m/^(?:0|[1-9][0-9]{0,9})\z/ || $seconds > $MAX_TRASHTIME;

    return int($seconds);
}

sub assert_valid_snapshot_name {
    my ($name) = @_;

    die "snapshot name '" . printable($name // '') . "' is not valid\n"
        if !defined($name) || $name !~ m/^$SNAPSHOT_NAME_RE\z/;

    return $name;
}

# For a storage that is added or changed: the password belongs into the
# setting 'password'. Among the mount options it is in /etc/pve/storage.cfg
# and on the command line of leil-mount, where every user of a node can read
# it. A storage that has it there from an earlier version keeps working.
sub assert_no_password_option {
    my ($value) = @_;

    for my $option (parse_options($value)) {
        my ($name) = split(/=/, $option, 2);
        die "lfsoptions: the mount option '$name' is not accepted for a storage that is added or"
            . " changed. Set the password of the master with the setting 'password' instead,"
            . " where it is not readable for every user of a node, and take the option out in"
            . " the same step: pvesm set <ID> --password --lfsoptions <the other options>, or"
            . " --delete lfsoptions if there are no others.\n"
            if lc($name) =~ $PASSWORD_OPTION_RE;
    }

    return;
}

# The mount option with the password of a storage of an earlier version, or
# undef.
sub password_in_options {
    my ($scfg) = @_;

    my @options = eval { parse_options($scfg->{lfsoptions} // '') };
    return (grep { lc($_) =~ $PASSWORD_OPTION_RE } map { (split(/=/, $_, 2))[0] } @options)[0];
}

# How to get it out of there. Not in two steps: with the password in both
# places, no node can mount the storage again.
my sub move_password_hint {
    my ($storeid) = @_;

    return "Move it in one step: 'pvesm set $storeid --password --lfsoptions <the other"
        . " options>', or '--delete lfsoptions' if there are no others";
}

sub assert_valid_config {
    my ($scfg) = @_;

    assert_valid_path($scfg->{path});
    assert_valid_master($scfg->{lfsmaster}) if defined($scfg->{lfsmaster});
    assert_valid_port($scfg->{lfsport}) if defined($scfg->{lfsport});
    assert_valid_subfolder($scfg->{lfssubfolder}) if defined($scfg->{lfssubfolder});
    assert_valid_options($scfg->{lfsoptions}) if defined($scfg->{lfsoptions});
    parse_goals($scfg->{lfsgoal}) if defined($scfg->{lfsgoal});
    assert_valid_trashtime($scfg->{lfstrashtime}) if defined($scfg->{lfstrashtime});

    return;
}

# The password of the master
#
# It is the sensitive setting 'password': Proxmox VE hands it to the hooks of
# this plugin and never writes it to /etc/pve/storage.cfg. It is kept as a
# file of options for leil-mount, which gets the name of the file with '-c'.
# That way the password is neither in the configuration that every user with
# access to the storage can read, nor in the process list of the nodes.

sub credentials_file {
    my ($storeid) = @_;

    PVE::JSONSchema::parse_storage_id($storeid); # dies unless it is safe as a file name
    return "$CRED_DIR/$storeid.pw";
}

my sub set_password {
    my ($storeid, $password) = @_;

    assert_valid_password($password);
    my $file = credentials_file($storeid);

    mkdir($CRED_DIR);
    PVE::Tools::file_set_contents($file, "sfspassword=$password\n", 0600);

    return;
}

my sub delete_password {
    my ($storeid) = @_;

    my $file = credentials_file($storeid);
    unlink($file) or $!{ENOENT} or die "unable to remove '$file' - $!\n";

    return;
}

# Returns the file with the password of the storage and its contents, or
# nothing if the storage has no password. Dies if the file holds anything but
# the one option that this plugin writes: leil-mount would take other options
# from it that nobody checked.
my sub read_credentials {
    my ($storeid) = @_;

    my $file = credentials_file($storeid);
    return if !-e $file;

    my $content = PVE::Tools::file_get_contents($file, 4096);
    die "the password file '$file' has unexpected contents - set the password again with:"
        . " pvesm set $storeid --password\n"
        if $content !~ m/^sfspassword=$PASSWORD_RE\n?\z/;

    return ($file, $content);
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

# Returns the mount option that limits the read cache of leil-mount, or undef if
# the options of the storage have a limit.
#
# Without a limit, the read cache of each mount can take 60 % of the memory of
# the node, for example during a backup. On a node that runs guests, that memory
# is not free. The kernel then ends leil-mount, and every guest on the node loses
# its disks.
my sub default_cache_limit {
    my (@options) = @_;

    return undef if grep { m/^readcachemaxsizepercentage(?:=|\z)/i } @options;

    return 'readcachemaxsizepercentage=' . CACHE_PERCENTAGE;
}

# Whether the mount program lists the option in its help. It does not mount with
# an option that it does not know.
my sub mount_program_knows {
    my ($program, $option) = @_;

    my ($name) = split(/=/, $option);
    my $found = 0;
    my $look = sub { $found = 1 if $_[0] =~ m/^\s*-o\s+\Q$name\E(?:[=\s]|\z)/; };
    eval {
        PVE::Tools::run_command(
            [$program, '--help'],
            timeout => 5,
            outfunc => $look,
            errfunc => $look,
            noerr => 1,
        );
    };

    return $found;
}

# Returns the arguments for leil-mount as a list, a checksum of everything that
# decides how the storage gets mounted, the option that mount_command() adds, or
# undef, and the checksum of a mount without that option. The latter is what
# version 0.3 recorded. No argument can start with '-' unless this function put
# it there.
#
#   -H <master> -P <port> -S <subfolder> -c <password file> -o <option> ... <path>
#
# Without $storeid, the storage is taken to have no password.
sub mount_arguments {
    my ($scfg, $storeid) = @_;

    my $path = assert_valid_path($scfg->{path});

    my @args;

    push @args, '-H', assert_valid_master($scfg->{lfsmaster}) if defined($scfg->{lfsmaster});
    push @args, '-P', assert_valid_port($scfg->{lfsport} // DEFAULT_PORT);
    push @args, '-S', normalize_subfolder($scfg->{lfssubfolder})
        if defined($scfg->{lfssubfolder});

    my @options = defined($scfg->{lfsoptions}) ? assert_valid_options($scfg->{lfsoptions}) : ();

    my ($password_file, $credentials) = defined($storeid) ? read_credentials($storeid) : ();
    if (defined($password_file)) {
        die "the storage has a password, and '$_' among its mount options - remove one of"
            . " them\n"
            for grep { lc($_) =~ $PASSWORD_OPTION_RE } map { (split(/=/, $_, 2))[0] } @options;
        push @args, '-c', $password_file;
    }

    push @args, '-o', $_ for @options;
    push @args, $path;

    my $cache_limit = default_cache_limit(@options);
    my $unlimited = Digest::SHA::sha1_hex(join("\0", @args, $credentials // ''));
    my $signature =
        defined($cache_limit)
        ? Digest::SHA::sha1_hex(join("\0", @args, $cache_limit, $credentials // ''))
        : $unlimited;

    return (\@args, $signature, $cache_limit, $unlimited);
}

# Returns the command as a list of arguments. It is run without a shell.
#
#   leil-mount -H <master> -P <port> -S <subfolder> -o <option> ... <path>
sub mount_command {
    my ($scfg, $storeid) = @_;

    my ($args, undef, $cache_limit) = mount_arguments($scfg, $storeid);
    my $program = find_leil_mount();

    if (defined($cache_limit)) {
        if (mount_program_knows($program, $cache_limit)) {
            splice(@$args, -1, 0, '-o', $cache_limit); # the path stays the last one
        } else {
            warn "$program does not know the option '$cache_limit'. Its read cache can take most"
                . " of the memory of this node: install a current LeilFS client\n";
        }
    }

    return [$program, $args->@*];
}

# The leil tool

# $purpose says what the tool is needed for, for the error message.
sub find_leil_tool {
    my ($purpose) = @_;

    for my $program (@LEIL_TOOL_PATHS) {
        return $program if -f $program && -x _;
    }

    my $node = PVE::INotify::nodename();
    my @places = @LEIL_TOOL_PATHS;
    my $last = pop @places;
    die "the LeilFS tool 'leil' is not installed on node '$node' (looked for "
        . join(', ', @places)
        . " and $last). It is needed $purpose.\n";
}

# Runs a command of the tool without a shell and returns the lines it printed.
# The caller makes sure that no argument can be taken for an option.
my sub run_leil {
    my ($purpose, $timeout, @args) = @_;

    my $tool = find_leil_tool($purpose);

    my @lines;
    eval {
        PVE::Tools::run_command(
            [$tool, @args],
            timeout => $timeout,
            errmsg => "leil $args[0] failed",
            outfunc => sub { push @lines, $_[0] },
            errfunc => sub { },
        );
    };
    if (my $err = $@) {
        # as for leil-mount, without the command line
        die "leil $args[0] did not finish within ${timeout}s\n" if $err =~ m/got timeout/;
        $err =~ s/^command '.*' failed: /leil $args[0] failed: /s;
        # makesnapshot prints why it failed among its other output, not as an error
        my ($reason) = map { m/\breturned error status \d+: (.*\S)/ ? $1 : () } @lines;
        $err =~ s/\s*\z/' - ' . printable($reason) . "\n"/e if defined($reason);
        die $err;
    }

    return @lines;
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
#
# remote-fs-pre.target is there for services that remote file systems need. If
# the servers of LeilFS run on the node itself and are ordered before that
# target (see 'pve-leilfs servers'), they are stopped after the scope, and not
# under running guests. Without such a service the target has no effect.
#
# Proxmox Backup Server can run on a node, too, and have a datastore on the
# storage. It keeps files open there, so it is stopped before the scope.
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
        '--property=After=network-online.target remote-fs-pre.target',
        '--property=Before=pve-guests.service pve-ha-lrm.service proxmox-backup.service'
            . ' proxmox-backup-proxy.service',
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

# Runs $code while nothing mounts or unmounts on $path. Does not wait: returns 0
# if something does.
my sub if_not_mounting {
    my ($path, $code) = @_;

    open(my $fh, '>>', mount_lock_file($path)) or return 0;
    flock($fh, LOCK_EX | LOCK_NB) or return 0;
    $code->();
    return 1;
}

# activate_storage() of Proxmox VE makes the folders for the content. If the
# storage is unmounted at that moment, they end up in the mount point itself, and
# leil-mount does not mount over them: the storage would stay offline until
# somebody removes them. rmdir() only takes away what is empty.
my sub remove_left_folders {
    my ($class, $scfg, $path) = @_;

    for my $vtype (sort keys plugindata()->{content}->[0]->%*) {
        my $dir = eval { $class->get_subdir($scfg, $vtype) } // next;
        next if $dir =~ m!/\.\.(?:/|\z)!;
        while (index($dir, "$path/") == 0) {
            rmdir($dir) or $!{ENOENT} or last;
            $dir = File::Basename::dirname($dir);
        }
    }

    return;
}

# Mounts the storage, which is not mounted. The caller holds the lock of the
# mount point.
my $MOUNT_WHILE_LOCKED = sub {
    my ($class, $storeid, $scfg) = @_;

    my $path = assert_valid_path($scfg->{path});

    PVE::JSONSchema::parse_storage_id($storeid);

    # name the storage for a setting that is not accepted, such as a
    # refused mount option of a storage that an earlier version added
    my $cmd = eval {
        assert_valid_config($scfg);
        [scope_command($storeid, $path), mount_command($scfg, $storeid)->@*];
    };
    die "unable to mount storage '$storeid': $@" if $@;

    $class->config_aware_base_mkdir($scfg, $path);
    assert_mountable_directory($storeid, $path);

    eval { wait_for_scope_exit($path) };
    die "unable to mount storage '$storeid' on '$path': $@" if $@;

    remove_left_folders($class, $scfg, $path);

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
};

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

# Children of probe_mount() that are still waiting for the mount, by path.
my $blocked = {};

# Asks the file system on $path for the directory itself, in a child process
# that is given up after a timeout: a mount whose master does not answer can
# block for a long time. Returns 0 if it answered, the error number if it
# answered with an error, and undef if it did not answer in time.
#
# Not with run_fork_with_timeout() of PVE::Tools: that waits until the child is
# gone, and a child that waits for the mount cannot be killed. The caller, for
# example pvestatd, would hang until the mount answers.
sub probe_mount {
    my ($path) = @_;

    # The one from before still waits, so there is nothing to ask. pvestatd would
    # otherwise leave one more of them behind every few seconds.
    if (my $pid = $blocked->{$path}) {
        return undef if waitpid($pid, POSIX::WNOHANG()) == 0;
        delete $blocked->{$path};
    }

    pipe(my $reader, my $writer) or return undef;
    my $pid = fork() // return undef;
    if (!$pid) {
        # It can outlive the caller. It must not keep a lock of the caller, or the
        # end of a pipe that somebody reads its output from.
        my $fd = fileno($writer);
        POSIX::close($_) for grep { $_ != $fd } 0 .. 1023;
        my $answer = (stat($path) ? 0 : $! + 0) . "\n";
        POSIX::write($fd, $answer, length($answer));
        POSIX::_exit(0);
    }
    close($writer);

    my $answer = eval {
        my $select = IO::Select->new($reader);
        my $end = Time::HiRes::time() + PROBE_TIMEOUT;
        my $line;
        while ((my $left = $end - Time::HiRes::time()) > 0) {
            next if !$select->can_read($left); # the time is over, or a signal
            sysread($reader, $line, 16);
            last;
        }
        $line;
    };
    my $err = $@; # from the alarm of a caller
    close($reader);

    kill('KILL', $pid);
    for my $try (1 .. 20) {
        last if waitpid($pid, POSIX::WNOHANG()) != 0;
        $blocked->{$path} = $pid if $try == 20;
        Time::HiRes::usleep(10_000);
    }
    die $err if $err;

    return defined($answer) && $answer =~ m/^([0-9]+)\n\z/ ? $1 + 0 : undef;
}

# Only changed by the test suite.
our $PROBE_MOUNT = \&probe_mount;

# Whether the process that served the mount on $path is gone. The kernel then
# answers every access with "Transport endpoint is not connected". Asked twice,
# so that one odd answer is not enough. A mount that does not answer at all,
# for example while its master is away, is not dead.
sub mount_is_dead {
    my ($path) = @_;

    for my $try (1, 2) {
        my $errno = $PROBE_MOUNT->($path);
        return 0 if !defined($errno) || $errno != Errno::ENOTCONN;
        Time::HiRes::usleep(300_000) if $try == 1;
    }

    return 1;
}

# Takes a mount without a process off $path, so that the storage can be
# mounted again. Returns whether it did.
#
# Guests that had files open on the mount got errors from the moment the
# process went away, and keep getting them: they have to be stopped and
# started. 'umount' fails as long as they run, so the mount is then detached
# with 'umount -l', which is safe here and only here: there is no process left
# that could still write to the files.
my sub remove_dead_mount {
    my ($storeid, $path) = @_;

    my $removed = 0;
    PVE::Tools::lock_file(
        mount_lock_file($path),
        LOCK_TIMEOUT,
        sub {
            return if !leilfs_is_mounted($path) || !mount_is_dead($path);

            my $quiet = sub { };
            eval {
                PVE::Tools::run_command(
                    [$UMOUNT, $path],
                    timeout => UMOUNT_TIMEOUT,
                    outfunc => $quiet,
                    errfunc => $quiet,
                );
            };
            if ($@) {
                PVE::Tools::run_command(
                    [$UMOUNT, '-l', $path],
                    timeout => UMOUNT_TIMEOUT,
                    errmsg => "unable to detach the dead mount on '$path'",
                    outfunc => $quiet,
                );
            }
            $removed = 1;
        },
    );
    die $@ if $@;

    return $removed;
}

# Records of the mounts of this node
#
# The file of a storage has up to three lines: the mount point, the checksum
# of mount_arguments() that it was mounted with, and the checksum of the goals
# and the trash time that this node has set. Version 0.2 wrote the first line
# only.

my sub state_file {
    my ($storeid) = @_;

    PVE::JSONSchema::parse_storage_id($storeid); # dies unless it is safe as a file name
    return "$STATE_DIR/$storeid";
}

my sub read_state_file {
    my ($file) = @_;

    open(my $fh, '<', $file) or return undef;
    chomp(my @lines = <$fh>);
    close($fh);

    return undef if !@lines;

    my ($path, @checksums) = @lines;
    my ($mount, $attributes) = map { ($_ // '') =~ m/^[0-9a-f]{40}\z/ ? $_ : '' } @checksums[0, 1];

    return { path => $path, mount => $mount, attributes => $attributes };
}

my sub read_state {
    my ($storeid) = @_;

    my $file = eval { state_file($storeid) } // return undef;
    return read_state_file($file);
}

# Never fails: a problem with the record must not take the storage offline.
my sub write_state {
    my ($storeid, $state) = @_;

    eval {
        File::Path::make_path($STATE_DIR, { mode => 0755 });
        PVE::Tools::file_set_contents(
            state_file($storeid),
            join("\n", $state->@{qw(path mount attributes)}) . "\n",
            0644,
        );
    };
    warn "storage '$storeid': unable to record the mount on '$state->{path}' - $@" if $@;

    return;
}

# Records that the storage is mounted on $path. $signature is the checksum of
# the arguments it was mounted with if this process just mounted it. A mount that
# was there already and has no such record was mounted by version 0.2 or by hand:
# without the limit of the read cache. For the rest, its settings are taken to be
# the current ones. The caller holds the lock of the mount point.
my sub note_mount {
    my ($storeid, $path, $signature, $just_mounted) = @_;

    my $old = read_state($storeid);
    my $known = $old && $old->{path} eq $path;

    return if $known && !$just_mounted && ($old->{mount} ne '' || !defined($signature));

    write_state(
        $storeid,
        {
            path => $path,
            mount => $signature // '',
            attributes => $known && !$just_mounted ? $old->{attributes} : '',
        },
    );

    return;
}

# Mounts the storage unless it is mounted. The lock makes sure that two
# processes of this node, for example pvestatd and an API worker, cannot both
# find the path unmounted and both run leil-mount.
my sub leilfs_mount {
    my ($class, $storeid, $scfg) = @_;

    my $path = assert_valid_path($scfg->{path});

    my $mounted = 0;
    PVE::Tools::lock_file(
        mount_lock_file($path),
        LOCK_TIMEOUT,
        sub {
            return if leilfs_is_mounted($path); # read again, now that we hold the lock
            $mounted = 1;
            $MOUNT_WHILE_LOCKED->($class, $storeid, $scfg);
            # A process that finds the new mount must not take it for an old one.
            note_mount($storeid, $path, eval { (mount_arguments($scfg, $storeid))[1] }, 1);
        },
    );
    die $@ if $@;

    # whether this process mounted it, or another one did in the meantime
    return $mounted;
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
        my $path = (read_state_file($file) // {})->{path};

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
        import => 1,
    };
    # the volume types of guests are content types since API version 17
    $content->{$_} = 1 for api() >= 17 ? qw(vm-vol vm-state ct-vol) : ();

    return {
        content => [$content, { images => 1, rootdir => 1 }],
        format => [{ raw => 1, qcow2 => 1, vmdk => 1 }, 'raw'],
        'sensitive-properties' => { password => 1 },
        # Only used by the form that Proxmox VE generates itself for plugins
        # without one (API version 17), should www/leilfs-storage.js not be loaded.
        'advanced-properties' => {
            map { $_ => 1 } qw(lfsoptions lfsgoal lfstrashtime lfsquota lfssnapshots)
        },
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
                . join(', ', sort keys %REFUSED_OPTIONS)
                . ", and options that are only for /etc/fstab, such as nofail.",
            type => 'string',
        },
        lfsgoal => {
            title => "Goal",
            description => "Name of the LeilFS goal (replication or erasure coding scheme)"
                . " for new files of the storage. Either one name, or a list that sets it by"
                . " content type, for example 'default=2,backup=ec_4_2'. Files that exist keep"
                . " their goal.",
            type => 'string',
        },
        lfstrashtime => {
            title => "Trash Time",
            description => "Seconds for which LeilFS keeps a deleted file of the storage"
                . " before its space is freed, for new files. Files that exist keep theirs.",
            type => 'integer',
            minimum => 0,
            maximum => $MAX_TRASHTIME,
        },
        lfsquota => {
            title => "Size from Quota",
            description => "Report the directory quota of the mounted folder as the size of"
                . " the storage, instead of the size of the whole LeilFS.",
            type => 'boolean',
            default => 0,
        },
        lfssnapshots => {
            title => "Snapshots of Raw Images",
            description => "Allow snapshots and linked clones of raw images, which are made"
                . " as copies that share their data on LeilFS ('leil makesnapshot').",
            type => 'boolean',
            default => 0,
        },
    };
}

# 'password' is the setting that the CIFS and other storage types of Proxmox
# VE use too. The options from 'format' to 'mkdir' are the ones of the NFS
# storage type, with the same meaning.
sub options {
    return {
        path => { optional => 1, fixed => 1 },
        lfsmaster => { optional => 1 },
        lfsport => { optional => 1 },
        lfssubfolder => { optional => 1, fixed => 1 },
        lfsoptions => { optional => 1 },
        password => { optional => 1 },
        lfsgoal => { optional => 1 },
        lfstrashtime => { optional => 1 },
        lfsquota => { optional => 1 },
        lfssnapshots => { optional => 1 },
        nodes => { optional => 1 },
        shared => { optional => 1 },
        disable => { optional => 1 },
        content => { optional => 1 },
        'content-dirs' => { optional => 1 },
        format => { optional => 1 },
        preallocation => { optional => 1 },
        bwlimit => { optional => 1 },
        'create-base-path' => { optional => 1 },
        'create-subdirs' => { optional => 1 },
        mkdir => { optional => 1 },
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

# Whether the settings need the leil tool on the nodes.
my sub needs_leil_tool {
    my ($scfg) = @_;

    return 'to set the goal of the storage (lfsgoal)' if defined($scfg->{lfsgoal});
    return 'to set the trash time of the storage (lfstrashtime)'
        if defined($scfg->{lfstrashtime});
    return 'to read the quota of the storage (lfsquota)' if $scfg->{lfsquota};
    return 'for snapshots of raw images (lfssnapshots)' if $scfg->{lfssnapshots};

    return undef;
}

# Runs on the node that handles the request, before the storage is written to
# the configuration. Dying here refuses the new storage with that message.
sub on_add_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;

    assert_valid_config($scfg);
    assert_no_password_option($scfg->{lfsoptions}) if defined($scfg->{lfsoptions});
    assert_valid_password($sensitive{password}) if defined($sensitive{password});

    my $node = PVE::INotify::nodename();
    my $used_here = !$scfg->{disable} && (!$scfg->{nodes} || $scfg->{nodes}->{$node});
    if ($used_here) {
        find_leil_mount();
        if (my $purpose = needs_leil_tool($scfg)) {
            find_leil_tool($purpose);
        }
    }

    # last, so that a storage that is refused leaves nothing behind
    if (defined($sensitive{password})) {
        set_password($storeid, $sensitive{password});
    } else {
        delete_password($storeid); # of an earlier storage with this name
    }

    return;
}

# Proxmox VE calls this one with the settings before the change and those that it
# takes away. A password on its own, while there is one among the mount options,
# would go unnoticed until no node can mount the storage again.
sub on_update_hook_full {
    my ($class, $storeid, $scfg, $update, $delete, $sensitive) = @_;

    my $option = password_in_options($scfg);
    die "the storage has '$option' among its mount options, and with a password in both places it"
        . " cannot be mounted. " . move_password_hint($storeid) . "\n"
        if defined($option)
        && defined($sensitive->{password})
        && !defined($update->{lfsoptions})
        && !grep { $_ eq 'lfsoptions' } ($delete // [])->@*;

    return $class->on_update_hook($storeid, $update, $sensitive->%*);
}

# Runs before a change of a storage is written to the configuration, with the
# settings that change. Dying here refuses the change with that message.
# 'path' and 'lfssubfolder' cannot change. Settings that stay as they are, and
# were accepted by an earlier version, do not keep other settings from being
# changed.
#
# A node that has the storage mounted keeps its mount, and what it was mounted
# with, until the storage is mounted again there: see remount().
sub on_update_hook {
    my ($class, $storeid, $update, %sensitive) = @_;

    assert_valid_master($update->{lfsmaster}) if defined($update->{lfsmaster});
    assert_valid_port($update->{lfsport}) if defined($update->{lfsport});
    if (defined($update->{lfsoptions})) {
        assert_valid_options($update->{lfsoptions});
        assert_no_password_option($update->{lfsoptions});
    }
    parse_goals($update->{lfsgoal}) if defined($update->{lfsgoal});
    assert_valid_trashtime($update->{lfstrashtime}) if defined($update->{lfstrashtime});
    assert_valid_password($sensitive{password}) if defined($sensitive{password});

    my $old = eval { PVE::Storage::config()->{ids}->{$storeid} } // {};

    my $node = PVE::INotify::nodename();
    my $new = { $old->%*, $update->%* };
    my $used_here = !$new->{disable} && (!$new->{nodes} || $new->{nodes}->{$node});
    if ($used_here) {
        if (my $purpose = needs_leil_tool($update)) {
            find_leil_tool($purpose);
        }
    }

    return if !exists($sensitive{password});

    if (defined($sensitive{password})) {
        set_password($storeid, $sensitive{password});
    } else {
        delete_password($storeid);
    }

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

    eval { delete_password($storeid) };
    warn "storage '$storeid': $@" if $@;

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

# Said once per process and storage, not every few seconds.
my $warned = {};

my sub warn_once {
    my ($storeid, $message) = @_;

    return if $warned->{$storeid}->{$message}++;
    warn "storage '$storeid': $message\n";

    return;
}

# For what pvestatd would otherwise do every few seconds: may_try() is true
# if $kind was not noted for $key within the last $RETRY_INTERVAL seconds.
my $noted = {};

my sub may_try {
    my ($kind, $key) = @_;

    my $last = $noted->{$kind}->{$key};
    return !defined($last) || $last + $RETRY_INTERVAL <= time();
}

my sub note_try {
    my ($kind, $key) = @_;

    $noted->{$kind}->{$key} = time();
    return 1;
}

# Quota

my $quota_cache = {};

# Asks LeilFS for the quota, see directory_quota().
my sub read_quota {
    my ($path, $purpose) = @_;

    my @lines = run_leil($purpose, QUOTA_TIMEOUT, 'repquota', '-n', '-a', $path);

    # The tool prints the path without symbolic links, with a '/' at the
    # end if a subfolder is mounted.
    my $parent = Cwd::realpath(File::Basename::dirname($path)) // '';
    my $real = ($parent eq '/' ? '' : $parent) . '/' . File::Basename::basename($path);

    for my $line (@lines) {
        next if $line !~ m{^\s*Directory\s+(?:\Q$path\E|\Q$real\E)/?\s+(\S.*?)\s*\z};
        # a limit that is not set can be 0 or '-'
        die "the output of 'leil repquota' was not understood: '" . printable($line) . "'\n"
            if $1 !~ m/^[+-]{2}\s+(\d+)\s+(?:\d+|-)\s+(\d+|-)\s+\d+\s+(?:\d+|-)\s+(?:\d+|-)\z/;
        my ($used, $hard) = ($1 + 0, $2 eq '-' ? 0 : $2 + 0);
        return $hard > 0 ? { used => $used, hard => $hard } : undef;
    }

    return undef;
}

=head3 directory_quota

    my $quota = PVE::Storage::Custom::LeilFSPlugin::directory_quota($path);

Returns the directory quota of C<$path> as a hash with C<used> and C<hard>,
both in bytes, or undef if the directory has no quota. C<$path> has to be the
mount point. Asks C<leil repquota>, at most once in C<$QUOTA_CACHE_TIME>
seconds. Dies if the tool is missing, fails, or prints something else than
leil-repquota(1) describes:

    <type> <ID> <+ or - for bytes, + or - for inodes> <used bytes> <soft
    limit> <hard limit> <used inodes> <soft limit> <hard limit>

This lists all quotas and picks the one of the mount point (type 'Directory',
its path as ID). C<leil repquota -d> on the mount point is no way to get it:
if a subfolder is mounted, LeilFS (5.13.0) answers for the root of the whole
file system.

=cut

sub directory_quota {
    my ($path) = @_;

    my $now = time();
    my $cached = $quota_cache->{$path};
    if ($cached && $cached->{time} + $QUOTA_CACHE_TIME > $now) {
        die $cached->{error} if defined($cached->{error});
        return $cached->{quota};
    }

    my $quota = eval { read_quota($path, 'to read the quota of the storage (lfsquota)') };
    my $err = $@;

    $quota_cache->{$path} = { time => $now, quota => $quota, error => $err || undef };
    die $err if $err;

    return $quota;
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;

    $cache->{mountdata} //= PVE::ProcFSTools::parse_proc_mounts();

    return undef if !eval { leilfs_is_mounted($scfg->{path} // '', $cache->{mountdata}) };

    my ($total, $avail, $used, $active) = $class->SUPER::status($storeid, $scfg, $cache);
    return undef if !defined($total);
    return ($total, $avail, $used, $active) if !$scfg->{lfsquota};

    # The quota of the folder is its size. No more of it is free than the
    # whole file system has free.
    my $quota = eval { directory_quota($scfg->{path}) };
    if (my $err = $@) {
        chomp $err;
        warn_once($storeid,
            "reporting the size of the whole file system instead of the quota - $err");
    }
    return ($total, $avail, $used, $active) if !$quota;

    my $quota_used = $quota->{used} < $quota->{hard} ? $quota->{used} : $quota->{hard};
    my $quota_avail = $quota->{hard} - $quota_used;
    $quota_avail = $avail if $avail < $quota_avail;

    return ($quota->{hard}, $quota_avail, $quota_used, $active);
}

# Goals and trash time

# Returns the directories that get a goal or the trash time, as a hash from
# the directory to the name of its goal, which can be undef: the mount point
# and the directories of the content types.
my sub attribute_directories {
    my ($class, $scfg) = @_;

    my $goals = defined($scfg->{lfsgoal}) ? parse_goals($scfg->{lfsgoal}) : {};

    my $dirs = { $scfg->{path} => $goals->{default} };
    for my $vtype (sort keys %{ $scfg->{content} // {} }) {
        my $key = $GUEST_VTYPE{$vtype} ? 'images' : $vtype;
        my $dir = eval { $class->get_subdir($scfg, $key) } // next;
        next if -l $dir || !-d _;
        $dirs->{$dir} = $goals->{$key} // $goals->{default};
    }

    return $dirs;
}

my sub attributes_signature {
    my ($class, $scfg) = @_;

    my $dirs = attribute_directories($class, $scfg);
    my $trashtime =
        defined($scfg->{lfstrashtime}) ? assert_valid_trashtime($scfg->{lfstrashtime}) : '';

    return Digest::SHA::sha1_hex(
        join("\0", (map { "$_=" . ($dirs->{$_} // '') } sort keys %$dirs), "trashtime=$trashtime"));
}

=head3 apply_attributes

    PVE::Storage::Custom::LeilFSPlugin->apply_attributes($storeid, $scfg);

Sets the goals of C<lfsgoal> and the trash time of C<lfstrashtime> on the
mount point, on the directories of the content types and on the directories
of the guests below C<images>. In LeilFS, a new file or directory takes both
from the directory it is created in, so this decides them for what the
storage gets from now on. Files that exist are not touched: changing them
makes LeilFS rewrite their data, which is for the administrator to start, with
C<leil setgoal -r>.

=cut

sub apply_attributes {
    my ($class, $storeid, $scfg) = @_;

    my $dirs = attribute_directories($class, $scfg);
    my $trashtime =
        defined($scfg->{lfstrashtime}) ? assert_valid_trashtime($scfg->{lfstrashtime}) : undef;

    my $images = eval { $class->get_subdir($scfg, 'images') };
    if (defined($images) && exists($dirs->{$images}) && opendir(my $dh, $images)) {
        for my $entry (readdir($dh)) {
            next if $entry !~ m/^[1-9][0-9]{2,8}\z/;
            next if -l "$images/$entry" || !-d _;
            $dirs->{"$images/$entry"} = $dirs->{$images};
        }
        closedir($dh);
    }

    # every directory is an absolute path, so none can be taken for an option
    my $run = sub {
        my ($purpose, $command, $value, @paths) = @_;
        while (my @some = splice(@paths, 0, 100)) {
            run_leil($purpose, TOOL_TIMEOUT, $command, $value, @some);
        }
    };

    my $by_goal = {};
    for my $dir (sort keys %$dirs) {
        push $by_goal->{ $dirs->{$dir} }->@*, $dir if defined($dirs->{$dir});
    }
    for my $goal (sort keys %$by_goal) {
        $run->('to set the goal of the storage (lfsgoal)', 'setgoal', $goal, $by_goal->{$goal}->@*);
    }

    $run->(
        'to set the trash time of the storage (lfstrashtime)',
        'settrashtime', $trashtime, sort keys %$dirs,
    ) if defined($trashtime);

    return;
}

# Sets goals and trash time if this node has not done so for these settings.
# Never fails: a storage without its goal still works, and says so.
my sub update_attributes {
    my ($class, $storeid, $scfg) = @_;

    my $signature = eval { attributes_signature($class, $scfg) } // return;
    my $state = read_state($storeid) // return;
    return if $state->{attributes} eq $signature;
    return if !may_try('attributes', $storeid);

    eval { $class->apply_attributes($storeid, $scfg) };
    if (my $err = $@) {
        note_try('attributes', $storeid); # a failure: not again right away
        chomp $err;
        warn_once($storeid, "goal or trash time not set, new files get the ones of LeilFS - $err");
        return;
    }

    $state->{attributes} = $signature;
    write_state($storeid, $state);

    return;
}

# A storage can be mounted while its settings are not, or no longer, accepted:
# mounted by an earlier version of this plugin, or changed in storage.cfg by
# hand. Leave the mount to the guests that use it, and say what will happen.
# Returns the two checksums of mount_arguments(), with and without the limit of
# the read cache, for settings that are accepted.
my sub check_settings_of_mount {
    my ($storeid, $scfg) = @_;

    my ($signature, $unlimited) = eval {
        assert_valid_config($scfg);
        (mount_arguments($scfg, $storeid))[1, 3];
    };
    return ($signature, $unlimited) if defined($signature);

    chomp(my $err = $@);
    warn_once($storeid, "$err - the storage stays mounted, but this node cannot mount it again,"
            . " for example after a reboot, until the setting is corrected");

    return;
}

# pvestatd calls this every few seconds for every enabled storage, so the
# usual case, a storage that is mounted, only looks at the mount table, asks the
# mount for an answer, and looks at the settings and the record of the mount.
sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    my $path = assert_valid_path($scfg->{path});
    my $node = PVE::INotify::nodename();

    $cache->{mountdata} //= PVE::ProcFSTools::parse_proc_mounts();

    # accepted for a storage of an earlier version, and worth saying once
    warn_once($storeid, "the password of the master is among its mount options, where every user"
            . " of a node can read it. " . move_password_hint($storeid))
        if defined(password_in_options($scfg));

    my $mounted = leilfs_is_mounted($path, $cache->{mountdata});

    if ($mounted) {
        # For a while after the master is back, or when it hangs, it takes
        # connections, but the mount does not answer. Everything below, and
        # status(), would wait for it.
        die "unable to activate storage '$storeid' - the mount on '$path' does not answer\n"
            if !defined($PROBE_MOUNT->($path));

        my ($signature, $unlimited) = check_settings_of_mount($storeid, $scfg);
        my $state = read_state($storeid);
        my $is_known = sub { $state && $state->{path} eq $path && $state->{mount} eq $_[0] };

        # Mounted with other settings than the storage has now. The mount
        # stays: taking it away is for the administrator to decide, with
        # 'pve-leilfs remount'. Another process can be mounting it right now, and
        # writes the record when it is done.
        if (
            !$is_known->($signature // '')
            && if_not_mounting(
                $path,
                sub {
                    note_mount($storeid, $path, $unlimited);
                    $state = read_state($storeid);
                },
            )
            && defined($signature)
            && !$is_known->($signature)
        ) {
            my $again = "until the storage is mounted again: run 'pve-leilfs remount $storeid' on"
                . " this node when no guest on it uses the storage, or reboot the node";
            warn_once($storeid, $is_known->($unlimited)
                ? "it was mounted on node '$node' without the limit for its read cache, by an"
                    . " earlier version of this plugin or by hand. It can take most of the memory"
                    . " of the node $again"
                : "its settings changed since it was mounted on node '$node'. The mount keeps the"
                    . " earlier ones $again");
        }
    }

    my $just_mounted = 0;
    if (!$mounted) {
        $just_mounted = leilfs_mount($class, $storeid, $scfg);
        $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts();
    }

    eval { $class->SUPER::activate_storage($storeid, $scfg, $cache) };
    if (my $err = $@) {
        # The directory does not answer. If the process of the mount is gone,
        # nothing brings it back but a new mount.
        my $recovered =
               !$just_mounted
            && mount_is_dead($path)
            && may_try('recover', $path)
            && note_try('recover', $path) # a mount that keeps dying is not replaced every time
            && remove_dead_mount($storeid, $path);
        die $err if !$recovered;

        warn "storage '$storeid': the process of the mount on '$path' was gone (\"Transport"
            . " endpoint is not connected\"), mounting the storage again. Guests on node"
            . " '$node' that had disks on it have to be stopped and started.\n";

        leilfs_mount($class, $storeid, $scfg);
        $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts();

        $class->SUPER::activate_storage($storeid, $scfg, $cache);
    }

    update_attributes($class, $storeid, $scfg)
        if defined($scfg->{lfsgoal}) || defined($scfg->{lfstrashtime});

    return;
}

=head3 remount

    PVE::Storage::Custom::LeilFSPlugin->remount($storeid, $scfg);

Unmounts the storage on this node and mounts it with the settings it has now.
For the command C<pve-leilfs remount>, after a change of master, port,
password or mount options, or after an upgrade of the LeilFS client.

Everything that can be checked is checked before the mount is touched: the
settings, the mount program, the password file, that the master answers, and
that no other storage uses the mount point. The unmount is a plain C<umount>,
which the kernel refuses while a file on the mount is open, so a storage that
guests use is left as it is. The lock of the mount point is held from the
unmount to the mount, so that no other process of this plugin mounts in
between.

What the lock cannot keep away are other programs: between the unmount and
the mount, the mount point is an empty directory on the disk of the node, and
a task that writes there in that moment writes to that disk. That is why this
is a command for the administrator and nothing the plugin does by itself.

=cut

sub remount {
    my ($class, $storeid, $scfg) = @_;

    my $path = assert_valid_path($scfg->{path});
    my $node = PVE::INotify::nodename();

    die "storage '$storeid' is disabled\n" if $scfg->{disable};
    die "storage '$storeid' is not for node '$node'\n"
        if $scfg->{nodes} && !$scfg->{nodes}->{$node};

    eval {
        assert_valid_config($scfg);
        mount_command($scfg, $storeid);
    };
    die "not touching the mount of storage '$storeid': $@" if $@;

    if (defined(my $master = $scfg->{lfsmaster})) {
        my $port = $scfg->{lfsport} // DEFAULT_PORT;
        die "not touching the mount of storage '$storeid': the master $master does not answer"
            . " on port $port from node '$node'\n"
            if !PVE::Network::tcp_ping($master, $port, 2);
    }

    if (my $other = configured_paths($storeid)->{$path}) {
        die "not touching the mount of storage '$storeid': storage '$other' uses the mount"
            . " point '$path' too\n";
    }

    my $was_mounted = 0;
    PVE::Tools::lock_file(
        mount_lock_file($path),
        LOCK_TIMEOUT,
        sub {
            if (leilfs_is_mounted($path)) {
                $was_mounted = 1;
                eval {
                    PVE::Tools::run_command(
                        [$UMOUNT, $path],
                        timeout => UMOUNT_TIMEOUT,
                        errmsg => 'umount failed',
                        outfunc => sub { },
                    );
                };
                if (my $err = $@) {
                    chomp $err;
                    die "storage '$storeid' is in use on node '$node' and stays mounted as it"
                        . " is ($err). Move or stop the guests that use it and try again.\n";
                }
            }

            eval { $MOUNT_WHILE_LOCKED->($class, $storeid, $scfg) };
            if (my $err = $@) {
                chomp $err;
                die "$err\nStorage '$storeid' is NOT mounted on node '$node' now. Correct its"
                    . " settings: the node then mounts it by itself.\n"
                    if $was_mounted;
                die "$err\n";
            }

            # Still under the lock: another process that looks at the storage
            # now must not find the new mount with the record of the old one.
            note_mount($storeid, $path, eval { (mount_arguments($scfg, $storeid))[1] }, 1);
        },
    );
    die $@ if $@;

    # content directories, goals and trash time
    $class->activate_storage($storeid, $scfg, {});

    return $was_mounted;
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    leilfs_unmount($scfg->{path});
    forget_mount($storeid);
    delete $cache->{mountdata} if $cache;

    return;
}

=head3 diagnose

    my $report = PVE::Storage::Custom::LeilFSPlugin->diagnose($storeid, $scfg);

Looks at a storage on this node and returns what it found as a list of
C<[$level, $text]>, where C<$level> is C<ok>, C<info>, C<warn> or C<fail>.
It changes nothing: it does not mount, unmount or write. Used by the command
C<pve-leilfs status>.

=cut

sub diagnose {
    my ($class, $storeid, $scfg) = @_;

    my @report;
    my $add = sub { push @report, [@_]; };
    my $try = sub {
        my ($code) = @_;
        my @result = eval { $code->() };
        return @result if !$@;
        chomp(my $err = $@);
        $add->('fail', $err);
        return;
    };

    my $node = PVE::INotify::nodename();
    my $path = $scfg->{path} // '';

    my $unused;
    $unused = "the storage is disabled" if $scfg->{disable};
    $unused //= "the storage is not for node '$node'" if $scfg->{nodes} && !$scfg->{nodes}->{$node};
    $add->('info', "$unused, so it does not get mounted here") if $unused;

    $add->('ok', 'the settings are valid') if $try->(sub { assert_valid_config($scfg); 1 });

    if (my ($program) = $try->(\&find_leil_mount)) {
        $add->('ok', "mount program: $program");
        my $cache_limit = eval { (mount_arguments($scfg, $storeid))[2] };
        $add->('warn', "it does not know the option '$cache_limit'. Its read cache can take most"
                . ' of the memory of this node. Install a current LeilFS client, then run'
                . " 'pve-leilfs remount $storeid' when no guest on this node uses the storage")
            if defined($cache_limit) && !mount_program_knows($program, $cache_limit);
    }
    if (my $purpose = needs_leil_tool($scfg)) {
        if (my ($tool) = $try->(sub { find_leil_tool($purpose) })) {
            $add->('ok', "tool: $tool");
        }
    }

    if (my ($has_password) = $try->(sub { (read_credentials($storeid))[0] ? 1 : 0 })) {
        my $option = password_in_options($scfg);
        if (defined($option) && $has_password) {
            $add->('fail', "the storage has a password, and '$option' among its mount options, so"
                . " it cannot be mounted again. Take the option out: 'pvesm set $storeid"
                . " --lfsoptions <the other options>', or '--delete lfsoptions' if there are no"
                . ' others');
        } elsif (defined($option)) {
            $add->('warn', 'the password of the master is among its mount options, where every'
                . ' user of a node can read it. ' . move_password_hint($storeid));
        } else {
            $add->('info', $has_password ? 'a password is set' : 'no password is set');
        }
    }

    my $master = $scfg->{lfsmaster};
    my $port = $scfg->{lfsport} // DEFAULT_PORT;
    if (!defined($master)) {
        $add->('info', 'no master is set, leil-mount uses its default');
    } elsif (eval { assert_valid_master($master); assert_valid_port($port); 1 }) {
        if (PVE::Network::tcp_ping($master, $port, 2)) {
            $add->('ok', "the master $master answers on port $port");
        } else {
            $add->('fail', "the master $master does not answer on port $port");
        }
    }

    my ($mounted) = $try->(sub { leilfs_is_mounted($path) });
    return \@report if !defined($mounted);

    if (!$mounted) {
        $add->($unused ? 'info' : 'fail', "not mounted on $path");
        return \@report;
    }
    $add->('ok', "mounted on $path");

    my $errno = $PROBE_MOUNT->($path);
    if (!defined($errno)) {
        $add->('fail', 'the mount does not answer within ' . PROBE_TIMEOUT . ' seconds');
    } elsif ($errno == Errno::ENOTCONN) {
        $add->('fail', 'the process of the mount is gone ("Transport endpoint is not connected")');
    } elsif ($errno) {
        local $! = $errno;
        $add->('fail', "the mount answers with an error: $!");
    } else {
        $add->('ok', 'the mount answers');
    }

    if (uses_systemd()) {
        my $unit = scope_unit_name($path);
        my $unit_state = unit_state($unit) // 'unknown';
        if ($unit_state eq 'active') {
            $add->('ok', "its process runs in the systemd unit $unit");
        } else {
            $add->('warn', "the systemd unit $unit is $unit_state: the process of the mount is"
                    . " not in a unit of its own (mounted by hand, or by version 0.1?)");
        }
    }

    my $state = read_state($storeid);
    my ($signature, $unlimited) = eval { (mount_arguments($scfg, $storeid))[1, 3] };
    my $recorded = $state && $state->{path} eq $path ? $state->{mount} : '';
    $add->('info', 'there is no record of the settings it was mounted with') if $recorded eq '';
    if (!defined($signature)) {
        # the reason is in a line above
    } elsif ($recorded eq $signature) {
        $add->('ok', 'it is mounted with the current settings');
    } elsif ($signature ne $unlimited && ($recorded eq '' || $recorded eq $unlimited)) {
        $add->('warn', 'it was mounted without the limit for its read cache, by an earlier version'
                . ' of this plugin or by hand. It can take most of the memory of this node until'
                . " it is mounted again: 'pve-leilfs remount $storeid', when no guest on this node"
                . ' uses it');
    } elsif ($recorded ne '') {
        $add->('warn', "it is mounted with earlier settings. The current ones take effect when"
                . " it is mounted again: 'pve-leilfs remount $storeid', when no guest on this"
                . " node uses it");
    }

    # everything below would wait for a mount that does not answer
    if ($errno || !defined($errno)) {
        $add->('info', 'goal, trash time and quota cannot be checked')
            if grep { defined($scfg->{$_}) } qw(lfsgoal lfstrashtime lfsquota);
        return \@report;
    }

    if (defined($scfg->{lfsgoal}) || defined($scfg->{lfstrashtime})) {
        my $attributes = eval { attributes_signature($class, $scfg) };
        if ($state && defined($attributes) && $state->{attributes} eq $attributes) {
            $add->('ok', 'goal and trash time are set');
        } else {
            $add->('warn', 'goal or trash time are not set by this node yet');
        }
    }

    if ($scfg->{lfsquota}) {
        my $quota_ok = eval {
            my $quota = directory_quota($path);
            $add->(
                $quota ? 'ok' : 'warn',
                $quota
                ? "quota: $quota->{used} of $quota->{hard} bytes used"
                : 'the folder has no quota, the size is the one of the whole file system',
            );
            1;
        };
        if (!$quota_ok) {
            chomp(my $err = $@);
            $add->('fail', $err);
        }
    }

    return \@report;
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

sub get_import_metadata {
    return PVE::Storage::DirPlugin::get_import_metadata(@_);
}

# Snapshots and clones of raw images
#
# Proxmox VE makes snapshots of qcow2 images inside the image. A raw image has
# no room for that, so on a storage of files it cannot have snapshots. LeilFS
# can copy a file without copying its data ('leil makesnapshot'): the copy
# shares the data with the original, and each of them only gets data of its
# own where it is written to later. With the setting 'lfssnapshots', a
# snapshot of a raw image is such a copy next to the image:
#
#   images/100/vm-100-disk-0.raw              the image
#   images/100/vm-100-disk-0.raw.snap-<name>  its snapshot <name>
#
# LeilFS shares the data in pieces of 64 MiB: the first write to a piece after
# a snapshot copies all of it, however small the write is.
#
# and a linked clone of a raw base image is such a copy, too, where Proxmox VE
# would make a qcow2 image on top of the base image.
#
# Proxmox VE lists as images the files that end in the name of a format, so it
# does not take the snapshots for images. For a guest that runs, it stops the
# guest (VM) or freezes its file systems (container, see
# volume_snapshot_needs_fsfreeze()) while the snapshots of its volumes are
# made.
#
# LeilFS counts a copy with its full size in the quota of the folder, see
# assert_quota_for_copy().
#
# Taking snapshots and cloning needs the setting. Removing a snapshot, rolling
# back to it and reading it work whenever the file is there, so that switching
# the setting off leaves no snapshot behind that cannot be removed.

my $SNAPSHOT_PURPOSE = 'for snapshots of raw images (lfssnapshots)';

# Whether $volname is a raw image of a guest.
my sub is_raw_image {
    my ($class, $volname) = @_;

    my ($vtype, undef, undef, undef, undef, undef, $format) = $class->parse_volname($volname);

    return $GUEST_VTYPE{$vtype} && defined($format) && $format eq 'raw';
}

my sub snapshot_file {
    my ($class, $scfg, $volname, $snap) = @_;

    assert_valid_snapshot_name($snap);

    return $class->SUPER::filesystem_path($scfg, $volname) . ".snap-$snap";
}

# Returns the names of the snapshots of the raw image in the file $path.
my sub snapshots_of {
    my ($path) = @_;

    my $name = File::Basename::basename($path);
    opendir(my $dh, File::Basename::dirname($path)) or return ();
    my @snapshots = sort map { m/^\Q$name\E\.snap-($SNAPSHOT_NAME_RE)\z/ ? $1 : () } readdir($dh);
    closedir($dh);

    return @snapshots;
}

# Removes the copies of or for the raw image in the file $path that were not
# put in place because the node or the task was stopped, see copy_file().
my sub remove_unfinished_copies {
    my ($path) = @_;

    my ($name, $dir) = (File::Basename::basename($path), File::Basename::dirname($path));
    opendir(my $dh, $dir) or return;
    my $copy_re = qr/\Q$name\E(?:\.snap-$SNAPSHOT_NAME_RE)?\.copy-[0-9]+-[0-9]+/;
    my @copies = map { m/^($copy_re)\z/ ? $1 : () } readdir($dh);
    closedir($dh);

    unlink("$dir/$_") for @copies;

    return;
}

# Makes the file $target a copy of the file $source that shares its data. It
# is an error if $target exists, unless $replace is set.
#
# 'leil makesnapshot' makes its file on the master, past the mount of this
# node, and the mount remembers for a moment what was in the directory before
# (mount option sfsdirentrycacheto, one second by default). In that moment, a
# new file would be missing in listings, and a replaced one would still open as
# the old file: a guest started then would run on the contents from before the
# rollback, and lose all it writes. So the copy gets a name of its own first,
# and is then put in place through the mount, which knows of it from then on.
my sub copy_file {
    my ($source, $target, $replace) = @_;

    my $copy = "$target.copy-$$-" . int(Time::HiRes::time() * 1000);
    eval {
        run_leil($SNAPSHOT_PURPOSE, TOOL_TIMEOUT, 'makesnapshot', $source, $copy);
        if ($replace) {
            rename($copy, $target) or die "unable to replace '$target' - $!\n";
        } else {
            link($copy, $target) or die "unable to create '$target' - $!\n";
        }
    };
    my $err = $@;
    unlink($copy); # after rename() there is none
    die $err if $err;

    return;
}

# Dies if a copy of the image $source would bring the folder of the storage over
# its hard quota.
#
# LeilFS counts the copy with its full size, but 'leil makesnapshot' only checks
# that the folder is not over its quota before the copy. After the copy, a write
# to the original or to the copy needs space of its own, also in a place that
# has data already, and LeilFS refuses that in a folder that is over its quota.
# A guest that could write until then would get write errors.
#
# A rollback is not checked: it replaces the image, so what the folder uses does
# not grow, other than for the moment between the copy and the rename.
my sub assert_quota_for_copy {
    my ($scfg, $storeid, $source) = @_;

    my ($quota, $size) = eval {
        my $quota = read_quota($scfg->{path}, $SNAPSHOT_PURPOSE) // return;

        # What LeilFS counts for the image: the parts that hold data, which can
        # be much less than the length of the file.
        my ($size) = map { m/^\s*size:\s+(\d+)\s*\z/ ? $1 + 0 : () }
            run_leil($SNAPSHOT_PURPOSE, QUOTA_TIMEOUT, 'dirinfo', $source);
        die "the output of 'leil dirinfo' was not understood\n" if !defined($size);

        return ($quota, $size);
    };
    if (my $err = $@) {
        chomp $err;
        warn "storage '$storeid': making a copy of '$source' without checking the quota of the"
            . " folder - $err\n";
        return;
    }
    return if !$quota || $quota->{used} + $size <= $quota->{hard};

    my $mib = sub { return sprintf('%.0f MiB', $_[0] / (1024 * 1024)) };
    die "storage '$storeid': the quota of the folder has no room for a copy of"
        . " '" . File::Basename::basename($source) . "'. "
        . $mib->($quota->{used}) . ' of ' . $mib->($quota->{hard}) . ' are used, and LeilFS counts'
        . ' the copy with ' . $mib->($size) . '. Above the quota, guests on this storage would get'
        . " write errors. Remove snapshots or disks, or raise the quota.\n";
}

sub filesystem_path {
    my ($class, $scfg, $volname, $snapname) = @_;

    return $class->SUPER::filesystem_path($scfg, $volname, $snapname)
        if !defined($snapname) || !is_raw_image($class, $volname);

    my ($path, $vmid, $vtype) = $class->SUPER::filesystem_path($scfg, $volname);
    $path = snapshot_file($class, $scfg, $volname, $snapname);

    return wantarray ? ($path, $vmid, $vtype) : $path;
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running, $opts) = @_;

    my @args = ($scfg, $feature, $storeid, $volname, $snapname, $running, $opts);

    return $class->SUPER::volume_has_feature(@args)
        if !$scfg->{lfssnapshots} || !is_raw_image($class, $volname);

    my $is_base = ($class->parse_volname($volname))[5];

    # a snapshot can be taken, and a full clone can be made from one
    return 1 if $feature eq 'snapshot' && !$is_base;
    return 1 if $feature eq 'copy' && $snapname;

    # the linked clone of a raw base image is a raw image
    if ($feature eq 'clone') {
        return undef if $snapname || !$is_base;
        my $formats = $opts->{valid_target_formats};
        return !defined($formats) || (grep { $_ eq 'raw' } @$formats) ? 1 : 0;
    }

    return $class->SUPER::volume_has_feature(@args);
}

# Containers have their file systems frozen while their snapshot is taken.
sub volume_snapshot_needs_fsfreeze {
    return 1;
}

sub volume_snapshot {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    return $class->SUPER::volume_snapshot($scfg, $storeid, $volname, $snap)
        if !is_raw_image($class, $volname);

    die "storage '$storeid' has snapshots of raw images switched off (setting 'lfssnapshots')\n"
        if !$scfg->{lfssnapshots};

    my $path = $class->SUPER::filesystem_path($scfg, $volname);
    my $file = snapshot_file($class, $scfg, $volname, $snap);

    die "snapshot '$snap' of '$storeid:$volname' exists already\n" if -e $file || -l $file;

    remove_unfinished_copies($path);
    assert_quota_for_copy($scfg, $storeid, $path);
    copy_file($path, $file);

    return undef;
}

sub volume_rollback_is_possible {
    my ($class, $scfg, $storeid, $volname, $snap, $blockers) = @_;

    return $class->SUPER::volume_rollback_is_possible($scfg, $storeid, $volname, $snap, $blockers)
        if !is_raw_image($class, $volname);

    die "can't rollback, snapshot '$snap' does not exist on '$storeid:$volname'\n"
        if !-f snapshot_file($class, $scfg, $volname, $snap);

    return 1;
}

# The image becomes a copy of the snapshot again. Other snapshots stay.
sub volume_snapshot_rollback {
    my ($class, $scfg, $storeid, $volname, $snap) = @_;

    return $class->SUPER::volume_snapshot_rollback($scfg, $storeid, $volname, $snap)
        if !is_raw_image($class, $volname);

    my $path = $class->SUPER::filesystem_path($scfg, $volname);
    my $file = snapshot_file($class, $scfg, $volname, $snap);

    die "snapshot '$snap' of '$storeid:$volname' does not exist\n" if !-f $file;

    remove_unfinished_copies($path);
    copy_file($file, $path, 1);

    return undef;
}

sub volume_snapshot_delete {
    my ($class, $scfg, $storeid, $volname, $snap, $running) = @_;

    return $class->SUPER::volume_snapshot_delete($scfg, $storeid, $volname, $snap, $running)
        if !is_raw_image($class, $volname);

    my $file = snapshot_file($class, $scfg, $volname, $snap);
    unlink($file)
        or $!{ENOENT}
        or die "unable to remove snapshot '$snap' of '$storeid:$volname' - $!\n";

    return undef;
}

# As the base plugin, but sure that the name is free. A listing of the
# directory can be a moment old (mount option sfsdirentrycacheto), and miss an
# image that another node has just made. Asking for one name is always answered
# by the master.
sub find_free_diskname {
    my ($class, $storeid, $scfg, $vmid, $fmt, $add_fmt_suffix) = @_;

    my @taken = map { $_->{volid} } $class->list_images($storeid, $scfg, $vmid)->@*;
    my $imagedir = $class->get_subdir($scfg, 'images') . "/$vmid";

    # ends at the latest when the base plugin runs out of names and dies
    while (1) {
        my $name = PVE::Storage::Plugin::get_next_vm_diskname(
            \@taken, $storeid, $vmid, $fmt, $scfg, $add_fmt_suffix,
        );
        return $name if !lstat("$imagedir/$name");
        push @taken, "$storeid:$vmid/$name";
    }
}

sub clone_image {
    my ($class, $scfg, $storeid, $volname, $vmid, $snap) = @_;

    my ($vtype, undef, undef, undef, undef, $is_base, $format) = $class->parse_volname($volname);

    return $class->SUPER::clone_image($scfg, $storeid, $volname, $vmid, $snap)
        if !$scfg->{lfssnapshots} || !$GUEST_VTYPE{$vtype} || ($format // '') ne 'raw';

    die "this storage type does not support clone_image on snapshot\n" if $snap;
    die "clone_image only works on base images\n" if !$is_base;
    die "clone_image: '$vmid' is not the ID of a guest\n" if $vmid !~ m/^[1-9][0-9]{2,8}\z/;

    my $source = $class->SUPER::filesystem_path($scfg, $volname);
    assert_quota_for_copy($scfg, $storeid, $source);

    my $imagedir = $class->get_subdir($scfg, 'images') . "/$vmid";
    File::Path::make_path($imagedir);

    my $name = $class->find_free_diskname($storeid, $scfg, $vmid, 'raw', 1);

    # The clone does not depend on the base image, so its name does not point
    # to it, and the base image can be removed while the clone exists.
    my $newvol = "$vmid/$name";

    my $target = $class->SUPER::filesystem_path($scfg, $newvol);

    copy_file($source, $target);

    # a base image is read-only, its clone must not be
    if (!chmod(0640, $target)) {
        my $err = $!;
        unlink($target);
        die "unable to make the clone '$target' writable - $err\n";
    }

    return $newvol;
}

# Removes the snapshots of a raw image with the image.
sub free_image {
    my ($class, $storeid, $scfg, $volname, $is_base, $format) = @_;

    my $path;
    my @snapshots;
    if (is_raw_image($class, $volname)) {
        $path = $class->SUPER::filesystem_path($scfg, $volname);
        @snapshots = snapshots_of($path);
    }

    remove_unfinished_copies($path) if defined($path);

    my $result = $class->SUPER::free_image($storeid, $scfg, $volname, $is_base, $format);

    if (@snapshots && !-e $path) {
        for my $snap (@snapshots) {
            unlink("$path.snap-$snap")
                or $!{ENOENT}
                or warn "unable to remove snapshot '$snap' of '$storeid:$volname' - $!\n";
        }
        rmdir(File::Basename::dirname($path)); # as the base plugin does, if it is empty now
    }

    return $result;
}

my sub assert_no_snapshots {
    my ($class, $storeid, $scfg, $volname, $action) = @_;

    return if !is_raw_image($class, $volname);

    my @snapshots = snapshots_of($class->SUPER::filesystem_path($scfg, $volname));
    die "unable to $action '$storeid:$volname': it has snapshots (" . join(', ', @snapshots) . ")\n"
        if @snapshots;

    return;
}

sub create_base {
    my ($class, $storeid, $scfg, $volname) = @_;

    assert_no_snapshots($class, $storeid, $scfg, $volname, 'make a base image of');

    return $class->SUPER::create_base($storeid, $scfg, $volname);
}

sub rename_volume {
    my ($class, $scfg, $storeid, $source_volname, @target) = @_;

    assert_no_snapshots($class, $storeid, $scfg, $source_volname, 'rename');

    return $class->SUPER::rename_volume($scfg, $storeid, $source_volname, @target);
}

1;
