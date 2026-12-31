#!/usr/bin/perl

# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# Tests the plugin with the Perl modules of Proxmox VE, a stand-in for
# leil-mount and a mount table in a file. Nothing is mounted, and the storage
# configuration of the system is neither read nor written.
#
# Needs libpve-storage-perl. Skipped where it is not installed.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../src";

use Fcntl ();
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use Digest::SHA ();
use POSIX qw(WNOHANG);
use Test::More;
use Time::HiRes ();

my $class;
my $installed_plugin;

BEGIN {
    $class = 'PVE::Storage::Custom::LeilFSPlugin';
    $installed_plugin = '/usr/share/perl5/PVE/Storage/Custom/LeilFSPlugin.pm';

    my $skip = sub {
        my ($reason) = $@ =~ m/^(.*?)(?: \(you may need| at |\n)/;
        plan skip_all => "the Perl modules of Proxmox VE are not available ($reason)";
    };

    # PVE::Storage loads the plugins below /usr/share/perl5/PVE/Storage/Custom
    # and sets all plugins up, once. If this package is installed, it finds
    # the plugin there and loads it from ../src, which is first in @INC.
    # Otherwise the plugin has to be registered before PVE::Storage is loaded.
    if (!-e $installed_plugin) {
        eval { require PVE::Storage::Plugin; require PVE::Storage::Custom::LeilFSPlugin; 1 }
            or $skip->();
        $class->register();
    }
    eval { require PVE::Storage; 1 } or $skip->();

    # what the plugin supports depends on the API version, which is known now
    PVE::Storage::Plugin->private()->{plugindata}->{leilfs} = $class->plugindata();
}

use PVE::Cluster;
use PVE::INotify;
use PVE::JSONSchema;
use PVE::ProcFSTools;
use PVE::Storage::Plugin;

is(PVE::Storage::Plugin->lookup('leilfs'), $class, 'storage type leilfs is handled by the plugin');
like($INC{'PVE/Storage/Custom/LeilFSPlugin.pm'}, qr{/src/PVE/}, 'testing the plugin of this tree');

{
    no warnings 'once';
    is_deeply(
        [@PVE::Storage::Custom::LeilFSPlugin::LEIL_MOUNT_PATHS],
        [qw(/usr/bin/leil-mount /usr/local/bin/leil-mount /usr/bin/sfsmount /usr/local/bin/sfsmount)],
        'the mount program is looked up as leil-mount first, then as sfsmount',
    );
}

my $node = PVE::INotify::nodename();
my $tmp = tempdir('leilfs-test-XXXXXX', TMPDIR => 1, CLEANUP => 1);

# The test environment: fake programs, mount table and storage configuration

my $mounts_file = "$tmp/mounts";
my $mount_log = "$tmp/leil-mount.log";
my $umount_log = "$tmp/umount.log";
my $bin = "$tmp/bin";
make_path($bin, "$tmp/usr-bin", "$tmp/usr-local-bin", "$tmp/state", "$tmp/lock", "$tmp/priv");

sub write_file {
    my ($file, $data, $mode) = @_;
    open(my $fh, '>', $file) or die "$file: $!";
    print {$fh} $data;
    close($fh);
    chmod($mode, $file) if $mode;
}

sub read_lines {
    my ($file) = @_;
    open(my $fh, '<', $file) or return ();
    chomp(my @lines = <$fh>);
    return @lines;
}

# Logs its arguments, one call per line, and adds a FUSE mount on its last
# argument to the mount table, after a moment in which a second caller could
# find the path unmounted.
# The help is a part of what version 5.13.0 prints.
my $help = <<'EOF';
if [ "$1" = --help ]; then
    echo '    -o readahead=KB             set max readahead'
    echo '    -o readcachemaxsizepercentage=P  specifies the maximum percentage of system memory for the read cache (default: 60%)'
    exit 0
fi
EOF
my $fake_leil_mount = <<"EOF";
#!/bin/sh
${help}sleep 0.3
echo "\$*" >> $mount_log
for path in "\$@"; do :; done
echo "leilfs#master:9421 \$path fuse rw,nosuid,nodev 0 0" >> $mounts_file
EOF

my $fake_umount = <<"EOF";
#!/bin/sh
echo "\$1" >> $umount_log
if [ -e $tmp/umount-fails ]; then echo "umount: \$1: target is busy." >&2; exit 32; fi
grep -v " \$1 fuse " $mounts_file > $mounts_file.new
mv $mounts_file.new $mounts_file
EOF

write_file("$bin/umount", $fake_umount, 0755);
write_file($mounts_file, "/dev/sda1 / ext4 rw 0 0\n");

{
    no warnings qw(once redefine);
    @PVE::Storage::Custom::LeilFSPlugin::LEIL_MOUNT_PATHS = map { "$tmp/$_" }
        qw(usr-bin/leil-mount usr-local-bin/leil-mount usr-bin/sfsmount usr-local-bin/sfsmount);
    $PVE::Storage::Custom::LeilFSPlugin::UMOUNT = "$bin/umount";
    $PVE::Storage::Custom::LeilFSPlugin::STATE_DIR = "$tmp/state";
    $PVE::Storage::Custom::LeilFSPlugin::LOCK_DIR = "$tmp/lock";
    $PVE::Storage::Custom::LeilFSPlugin::CRED_DIR = "$tmp/priv/storage";
    @PVE::Storage::Custom::LeilFSPlugin::LEIL_TOOL_PATHS = map { "$tmp/$_" }
        qw(usr-bin/leil usr-local-bin/leil);
    # the mount point of a test is a directory, which always answers
    $PVE::Storage::Custom::LeilFSPlugin::PROBE_MOUNT = sub { return $main::probe_result->($_[0]) };
    # no systemd, except where a test brings stand-ins for its programs
    $PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUNTIME_DIR = "$tmp/no-systemd";
    $PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUN = "$bin/systemd-run";
    $PVE::Storage::Custom::LeilFSPlugin::SYSTEMCTL = "$bin/systemctl";

    *PVE::ProcFSTools::parse_proc_mounts = sub {
        open(my $fh, '<', $mounts_file) or die "$mounts_file: $!";
        local $/ = undef;
        return PVE::ProcFSTools::parse_mounts(<$fh>);
    };
}

our $probe_result = sub { return 0 };

# the option that limits the read cache of every mount, unless the storage has one
my @limit = ('-o', 'readcachemaxsizepercentage=10');

# Whether a master answers: undef asks the network, as the plugin does.
our $master_answers = 1;
{
    no warnings qw(redefine);
    my $tcp_ping = \&PVE::Network::tcp_ping;
    *PVE::Network::tcp_ping = sub { return $master_answers // $tcp_ping->(@_) };
}

my $storage_cfg = '';
my $cfs_mounted = 1;
{
    no warnings qw(redefine);
    *PVE::Storage::config = sub {
        return PVE::Storage::Plugin->parse_config('storage.cfg', $storage_cfg);
    };
    *PVE::Cluster::check_cfs_is_mounted = sub {
        die "pve configuration filesystem (pmxcfs) not mounted\n" if !$cfs_mounted;
        return 1;
    };
}

sub install_leil_mount {
    my ($dir, $name) = @_;
    write_file("$tmp/$dir/" . ($name // 'leil-mount'), $fake_leil_mount, 0755);
}

sub parse {
    my ($raw) = @_;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    my $cfg = PVE::Storage::Plugin->parse_config('storage.cfg', $raw);
    return ($cfg, \@warnings);
}

sub warnings_of {
    my ($code) = @_;
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    $code->();
    return join('', @warnings);
}

# API version and plugin data

my $apiver = PVE::Storage::APIVER();
my $api = $class->api();
ok($api >= 12 && $api <= 17, "api() is $api");
is($api, $apiver, 'api() is the version of this Proxmox VE') if $apiver >= 12 && $apiver <= 17;
is($class->type(), 'leilfs', 'type');

my $pd = $class->plugindata();
is_deeply(
    [sort grep { !m/^(?:vm-vol|vm-state|ct-vol)$/ } keys $pd->{content}->[0]->%*],
    [qw(backup images import iso rootdir snippets vztmpl)],
    'content types',
);
is_deeply([sort keys $pd->{format}->[0]->%*], [qw(qcow2 raw vmdk)], 'image formats');
is_deeply($pd->{'sensitive-properties'}, { password => 1 }, 'the password is a sensitive property');

is_deeply(
    [sort keys $class->options()->%*],
    [
        sort qw(path lfsmaster lfsport lfssubfolder lfsoptions password lfsgoal lfstrashtime
            lfsquota lfssnapshots nodes shared disable content content-dirs format preallocation
            bwlimit create-base-path create-subdirs mkdir prune-backups max-protected-backups)
    ],
    'accepted settings',
);

# Reading /etc/pve/storage.cfg, as written by hand or by an earlier version

my ($cfg, $warnings) = parse(<<'EOF');
leilfs: old
	path /mnt/leilfs
	lfsmaster leil-master.example.com
	lfsport 9421
	lfssubfolder /proxmox
	lfsoptions big_writes,cache=1
	content images,rootdir,iso,vztmpl,backup,snippets
	nodes node1,node2
	prune-backups keep-last=3
	max-protected-backups 7

leilfs: minimal
	lfsmaster 192.0.2.10

leilfs: notshared
	lfsmaster 2001:db8::10
	shared 0
	disable

leilfs: from01
	path /mnt/pve/from01
	lfsmaster sfs_master_1.local
	lfssubfolder pve/
	lfsoptions -o cacheexpirationtime=12000 -o x=1
	nodes node1

leilfs: refused
	path /mnt/pve/refused
	lfsmaster leil_master
	lfsoptions big_writes, NonEmpty
EOF

is_deeply($warnings, [], 'a valid configuration is read without warnings');
my $old = $cfg->{ids}->{old};
is($old->{type}, 'leilfs', 'section type');
is($old->{path}, '/mnt/leilfs', 'path');
is($old->{lfsmaster}, 'leil-master.example.com', 'lfsmaster');
is($old->{lfsport}, 9421, 'lfsport');
is($old->{lfssubfolder}, '/proxmox', 'lfssubfolder');
is($old->{lfsoptions}, 'big_writes,cache=1', 'lfsoptions');
is($old->{shared}, 1, 'a storage without "shared" is shared');
is_deeply($old->{nodes}, { node1 => 1, node2 => 1 }, 'nodes');
is($old->{'max-protected-backups'}, 7, 'max-protected-backups');
is($old->{'prune-backups'}, 'keep-last=3', 'prune-backups');
is_deeply(
    [sort keys $old->{content}->%*],
    [qw(backup images iso rootdir snippets vztmpl)],
    'content',
);

my $minimal = $cfg->{ids}->{minimal};
is($minimal->{path}, '/mnt/pve/minimal', 'default path');
is($minimal->{shared}, 1, 'default shared');
is($minimal->{lfsport}, undef, 'no port stored unless set');
is_deeply($minimal->{content}, { images => 1, rootdir => 1 }, 'default content');

is($cfg->{ids}->{notshared}->{shared}, 0, '"shared 0" is kept');
is($cfg->{ids}->{notshared}->{disable}, 1, 'disable');

# settings as version 0.1 accepted them are read as they are
my $from01 = $cfg->{ids}->{from01};
is($from01->{lfsmaster}, 'sfs_master_1.local', 'a host name with "_"');
is($from01->{lfssubfolder}, 'pve/', 'a subfolder without a leading "/"');
is($from01->{lfsoptions}, '-o cacheexpirationtime=12000 -o x=1', 'options with "-o" and spaces');
# ... also a mount option that this version refuses: the storage must not
# vanish from the configuration, or lose its options without a word
my $refused = $cfg->{ids}->{refused};
is($refused->{type}, 'leilfs', 'a storage with a refused mount option stays known');
is($refused->{lfsoptions}, 'big_writes, NonEmpty', '... with its options');

my $written = PVE::Storage::Plugin->write_config('storage.cfg', $cfg);
like($written, qr/^leilfs: old\n(?:\t.*\n)*\tshared 1\n/m, '"shared 1" is written');
my ($again) = parse($written);
is_deeply(
    { map { $_ => $again->{ids}->{$_} } qw(old minimal notshared from01 refused) },
    { map { $_ => $cfg->{ids}->{$_} } qw(old minimal notshared from01 refused) },
    'writing and reading the configuration gives the same',
);

# Values in the file that the plugin does not accept: they are not dropped,
# so that the storage is not mounted from another place or in another way.
# (A port that is no number is dropped by Proxmox VE, which checks the type.)

($cfg, $warnings) = parse(<<'EOF');
leilfs: bad
	path /mnt/pve/bad
	lfsmaster master;reboot
	lfsport 99999
	lfssubfolder ../../etc
	lfsoptions allow_other;touch /tmp/x
EOF
is(scalar($warnings->@*), 1, 'one warning, for the port') or diag(explain($warnings));
like($warnings->[0], qr/unable to parse value of 'lfsport'/, '... from Proxmox VE');
my $bad = $cfg->{ids}->{bad};
is($bad->{type}, 'leilfs', 'the section with bad values is still there');
is($bad->{lfsmaster}, 'master;reboot', 'lfsmaster is kept as written');
is($bad->{lfssubfolder}, '../../etc', 'lfssubfolder is kept as written');
is($bad->{lfsoptions}, 'allow_other;touch /tmp/x', 'lfsoptions is kept as written');

# What the plugin accepts for the settings

my %values = (
    lfsmaster => {
        good => [
            'master', 'leil-master.example.com', '192.0.2.1', '2001:db8::1',
            # host names with '_', as version 0.1 accepted them
            'leil_master', 'sfs_master_1.local', '_srv.example.com', 'a_-_b',
        ],
        bad => [
            '', 'a b', 'a;b', '-H', '-leil', 'leil-', 'master:9421', 'a/b', '$(id)', "a\nb",
            "master\n", '.master', 'master.', 'a..b', 'a b_c', 'a|b', 'a&b', '`id`', 'a,b',
            ('a' x 64), 'x' . ('.abcdefghi' x 26),
        ],
    },
    lfsport => {
        good => [1, 9421, 65535],
        bad => [0, 65536, -1, '9421a', '', '1e3', ' 9421'],
    },
    lfssubfolder => {
        good => ['/', '/pve', 'pve', '/a/b_c/d.e', 'a/b/', '/pve-1/x+y'],
        bad => [
            '', '//', '/a//b', '..', '/..', '/a/../b', './a', '/a b', '/a;b', '-S', '/-a', '/a/$b',
            '/a`b`', "/a\nb", '/a\\b', '/.hidden', '/a|b', '/a&b',
        ],
    },
    lfsoptions => {
        good => [
            'ro', 'ro,noatime', 'cache=1', 'a=b,c', 'big_writes,opt.x-y=/a/b:c@d%1+2',
            # forms that version 0.1 accepted
            'a=1, b=2', 'a=1 ,b=2', ' a=1 , b=2 ', 'cacheexpirationtime=12000 x=1',
            '-o cacheexpirationtime=12000 -o x=1', '-o a,b', "a\tb", 'a=b c', 'a -o b',
            # names that only contain a refused one
            'nodebug', 'debugger=1', 'sfsmasterx', 'my.fsname=x', 'sfs.master=x', 'port=1',
            'fsmaster2', 'sfsioretries=30', 'sfscachemode=AUTO',
            # a switch of leil-mount that ends in "password" and carries none
            'sfsdonotrememberpassword', 'ro,SfsDoNotRememberPassword',
        ],
        bad => [
            '', ' ', ',', 'a,,b', ',a', 'a,', 'a , , b', '-o', 'a -o', '-o -o a', '-o,a', '-x', '-oa',
            '--opt', '-o -x', '=x', 'a=', 'a=b=c', 'a;b', 'a=$(id)', 'a=`id`', "a\nb", "a\rb",
            'a="b"', "a='b'", 'a|b', 'a&b', 'a>b', 'a<b', 'a\\b', 'a*', '1a', 'a=b;c', "a\0b",
            ('a,' x 600) . 'a',
            # refused options, whatever their case and wherever they are
            'debug', 'nonempty', 'sfsdebug', 'sfsmeta', 'sfsmaster=other', 'sfsport=1',
            'askpassword', 'AskPassword', 'sfsdelayedinit', 'SfsDelayedInit', 'ro,SFSDELAYEDINIT',
            'sfscfgfile=/etc/x', 'SfsCfgFile=/tmp/x', 'xfsmaster=other', 'AbcFsPort=1',
            'sfsaskpassword', 'XfsAskPassword',
            'leilfssubfolder=/x', 'fsmeta', 'ro,qfscfgfile=/etc/x', 'zfsdebug', 'xfsdelayedinit',
            'sfssubfolder=/x', 'fsname=x', 'subtype=y', 'NonEmpty', 'DEBUG', 'SfsMaster=other',
            'SFSSUBFOLDER=/x', 'FsName=x', 'ro,nonempty', 'ro, Debug', '-o ro -o NONEMPTY',
            'sfsmeta ro', 'a=1 subtype=b',
            # words for lines of /etc/fstab, with which leil-mount does not mount
            '_netdev', 'auto', 'bg', 'comment=x', 'defaults', 'fail', 'fg', 'group', 'noauto', 'nofail',
            'nouser', 'owner', 'user', 'users', 'x-systemd.automount', 'x-gvfs-show', 'x-systemd.requires=a',
            'NoFail', 'X-mount.mkdir', 'ro,nofail', 'ro, _NetDev', '-o ro -o nofail', 'nofail ro',
        ],
    },
);

# The port has a schema that Proxmox VE checks, for requests and for the file
for my $value ($values{lfsport}->{good}->@*) {
    ok(eval { $class->check_value('leilfs', 'lfsport', $value, 'x'); 1 }, "lfsport '$value' is valid")
        or diag($@);
}
for my $value ($values{lfsport}->{bad}->@*) {
    ok(!eval { $class->check_value('leilfs', 'lfsport', $value, 'x'); 1 }, "lfsport '$value' is refused");
}
# ... and Proxmox VE refuses a line feed in any value
ok(!eval { $class->check_value('leilfs', $_, "a\nb", 'x'); 1 }, "$_ with a line feed is refused")
    for qw(lfsmaster lfssubfolder lfsoptions);

# The other settings are checked by the plugin: when a storage is added, ...
my $base = { type => 'leilfs', path => '/mnt/pve/x', disable => 1 };
my $shown = sub { return $_[0] =~ s/([^\x20-\x7e])/sprintf('\\x%02x', ord($1))/ger =~ s/^(.{40}).+/$1.../r };
for my $key (qw(lfsmaster lfsport lfssubfolder lfsoptions)) {
    for my $value ($values{$key}->{good}->@*) {
        ok(eval { $class->on_add_hook('xx', { $base->%*, $key => $value }); 1 },
            "add: $key '" . $shown->($value) . "' is valid")
            or diag($@);
    }
    for my $value ($values{$key}->{bad}->@*) {
        ok(!eval { $class->on_add_hook('xx', { $base->%*, $key => $value }); 1 },
            "add: $key '" . $shown->($value) . "' is refused");
        like($@, qr/^\Q$key\E '/, '... with an error that names the setting') if $value ne '';
    }
}
# ... when it is changed, by whichever hook this version of Proxmox VE calls, ...
my @update_hooks = (sub { $class->on_update_hook('xx', $_[0]) });
push @update_hooks, sub { $class->on_update_hook_full('xx', { $base->%* }, $_[0], [], {}) }
    if $class->can('on_update_hook_full');
for my $key (qw(lfsmaster lfsport lfsoptions)) {
    for my $hook (@update_hooks) {
        ok(eval { $hook->({ $key => $_ }); 1 }, "update: $key '" . $shown->($_) . "' is valid")
            for $values{$key}->{good}->@*;
        ok(!eval { $hook->({ $key => $_ }); 1 }, "update: $key '" . $shown->($_) . "' is refused")
            for $values{$key}->{bad}->@*;
    }
}
# an old setting that stays does not keep the others from being changed
ok(eval { $_->({ nodes => { node1 => 1 }, content => { images => 1 } }); 1 },
    'update of other settings does not look at the options the storage has')
    for @update_hooks;

# ... and right before a value is used
my %assert = map { $_ => $class->can("assert_valid_$_") } qw(master port subfolder options);
for my $key (sort keys %values) {
    my $check = $assert{ $key =~ s/^lfs//r };
    ok(eval { $check->($_); 1 }, "check before use: $key '" . $shown->($_) . "' is valid")
        for $values{$key}->{good}->@*;
    ok(!eval { $check->($_); 1 }, "check before use: $key '" . $shown->($_) . "' is refused")
        for $values{$key}->{bad}->@*;
}

# The refused option is named, in the case it was written in
ok(!eval { $class->can('assert_valid_options')->('ro, NonEmpty'); 1 }, 'a refused option');
like($@, qr/^lfsoptions 'ro, NonEmpty' is not valid: the mount option 'NonEmpty' is not allowed \(not allowed are askpassword, debug, fsname, nonempty, sfscfgfile, sfsdebug, sfsdelayedinit, sfsmaster, sfsmeta, sfsport, sfssubfolder, subtype, in upper or lower case\)$/,
    'is named in the error, with the list of refused options');

# A word for /etc/fstab is named too, and the message says what to do
for my $case (['nofail', 'nofail'], ['ro, NoFail', 'NoFail'], ['_netdev,ro', '_netdev'], ['x-systemd.automount', 'x-systemd.automount']) {
    my ($options, $name) = $case->@*;
    ok(!eval { $class->can('assert_valid_options')->($options); 1 }, "the /etc/fstab option in '$options'");
    is($@, "lfsoptions '$options' is not valid: '$name' is an option for /etc/fstab, which leil-mount does not know."
        . " Leave it out: Proxmox VE mounts the storage by itself, and a node also starts without it\n",
        'is named in the error, with what to do');
}
# Options that only look like one of them stay as they are
ok(eval { $class->can('assert_valid_options')->($_); 1 }, "'$_' is not taken for an option of /etc/fstab")
    for qw(ro noatime noexec sync async allow_other user_id=0 autoconf xattr sfsioretries=120);
ok(!eval { $class->can('assert_valid_options')->('_other'); 1 }, 'no other option can start with _');

# Every form of the options gives the same clean list
my $parse_options = $class->can('parse_options');
my %lists = (
    'a=1,b=2' => ['a=1', 'b=2'],
    'a=1, b=2' => ['a=1', 'b=2'],
    ' a=1 ,b=2 ' => ['a=1', 'b=2'],
    'cacheexpirationtime=12000 x=1' => ['cacheexpirationtime=12000', 'x=1'],
    '-o cacheexpirationtime=12000 -o x=1' => ['cacheexpirationtime=12000', 'x=1'],
    '-o a,b  c , d -o e' => ['a', 'b', 'c', 'd', 'e'],
    "a\tb" => ['a', 'b'],
    'Big_Writes,CACHE=Value' => ['Big_Writes', 'CACHE=Value'],
);
is_deeply([$parse_options->($_)], $lists{$_}, 'options of "' . $shown->($_) . '"') for sort keys %lists;
is_deeply([$parse_options->('ro,NonEmpty')], ['ro', 'NonEmpty'],
    'parse_options() only splits, what is refused is decided after it');

# The subfolder is passed with a leading "/" and without a trailing one
my %folders = ('pve' => '/pve', '/pve' => '/pve', 'pve/' => '/pve', 'a/b/' => '/a/b', '/a/b' => '/a/b', '/' => '/');
is($class->can('normalize_subfolder')->($_), $folders{$_}, "subfolder '$_' is passed as '$folders{$_}'")
    for sort keys %folders;

my @good_paths = ('/mnt/pve/leilfs', '/mnt/leilfs', '/srv/leil_1/a.b', '/data', "$tmp/mnt/a");
my @bad_paths = (
    undef, '', 'mnt/leilfs', '/', '//mnt/x', '/mnt//x', '/mnt/x/', '/mnt/../etc', '/mnt/./x',
    '/mnt/x y', '/mnt/x;y', '/mnt/$(id)', '/mnt/`id`', "/mnt/x\ny", '/mnt/-x', '/mnt/x|y',
    '/mnt/x&y', '/mnt/x*', '/mnt/' . ('a' x 1100),
    # system directories
    '/etc', '/etc/pve', '/usr/local/leilfs', '/run/leilfs', '/root/leilfs', '/proc/x', '/dev/shm/x',
    '/mnt', '/mnt/pve', '/var', '/var/lib', '/var/lib/vz', '/tmp', '/home', '/srv',
    '/var/lib/lxcfs', '/var/lib/lxcfs/proc',
);
ok(eval { $class->can('assert_valid_path')->($_); 1 }, "path '$_' is valid") for @good_paths;
for my $path (@bad_paths) {
    my $shown = defined($path) ? substr($path =~ s/\n/\\n/gr, 0, 40) : '(none)';
    ok(!eval { $class->can('assert_valid_path')->($path); 1 }, "path '$shown' is refused");
}

# Adding and updating through the API

my $new = $class->check_config('new', { lfsmaster => 'master', content => 'images' }, 1, 1);
is($new->{path}, '/mnt/pve/new', 'a new storage gets /mnt/pve/<ID> as path');
is($new->{shared}, 1, 'a new storage is shared');
is($class->check_config('new', { lfsmaster => 'm', shared => 0 }, 1, 1)->{shared},
    0, 'unless it is added with shared=0');

my $update = $class->check_config('new', { lfsmaster => 'other', lfsoptions => 'ro' }, 0, 1);
is_deeply(
    $update,
    { type => 'leilfs', lfsmaster => 'other', lfsoptions => 'ro' },
    'an update only holds what it changes',
);
for my $fixed (qw(path lfssubfolder)) {
    ok(!eval { $class->check_config('new', { $fixed => '/x' }, 0, 1); 1 }, "$fixed cannot be changed");
    like($@, qr/fixed parameter/, "... with the error of Proxmox VE");
}

# leil-mount: looked up in four places, clear error without it

my $scfg = {
    type => 'leilfs',
    path => "$tmp/mnt/one",
    lfsmaster => 'leil-master.example.com',
    lfsport => 9500,
    lfssubfolder => '/proxmox',
    lfsoptions => 'big_writes,cache=1',
    content => { images => 1, iso => 1, backup => 1 },
    shared => 1,
};

ok(!eval { $class->can('find_leil_mount')->(); 1 }, 'leil-mount is not installed');
like($@, qr/^leil-mount is not installed on node '\Q$node\E' \(looked for \S+usr-bin\/leil-mount, \S+usr-local-bin\/leil-mount, \S+usr-bin\/sfsmount and \S+usr-local-bin\/sfsmount\)\. Install the LeilFS client/,
    'the error says what is missing, on which node and where it was looked for');

ok(!eval { $class->activate_storage('one', $scfg, {}); 1 }, 'no activation without leil-mount');
like($@, qr/leil-mount is not installed/, '... with the same clear error');
ok(!-e "$tmp/mnt/one", '... and before anything is created');

ok(!eval { $class->on_add_hook('one', $scfg); 1 }, 'a storage cannot be added without leil-mount');
like($@, qr/leil-mount is not installed/, '... with the same clear error');
ok(eval { $class->on_add_hook('one', { $scfg->%*, nodes => { othernode => 1 } }); 1 },
    '... unless this node does not use it')
    or diag($@);
ok(eval { $class->on_add_hook('one', { $scfg->%*, disable => 1 }); 1 }, '... or it is disabled')
    or diag($@);
ok(!eval { $class->on_add_hook('one', { $scfg->%*, path => '/etc/pve', disable => 1 }); 1 },
    'a storage on a system directory cannot be added');
like($@, qr/system directory/, '... with a clear error');
ok(!eval { $class->on_add_hook('one', { $scfg->%*, path => '/mnt/a;b', disable => 1 }); 1 },
    'a storage with a bad path cannot be added');

# installed from the last place to the first: each one takes over
my $find = $class->can('find_leil_mount');
write_file("$tmp/usr-bin/leil-mount", "not executable\n", 0644);
ok(!eval { $find->(); 1 }, 'a file that cannot be executed is not the program');
unlink("$tmp/usr-bin/leil-mount");

install_leil_mount('usr-local-bin', 'sfsmount');
is($find->(), "$tmp/usr-local-bin/sfsmount", 'found as /usr/local/bin/sfsmount');
ok(eval { $class->on_add_hook('one', $scfg); 1 }, 'a storage can be added with sfsmount alone')
    or diag($@);
is($class->can('mount_command')->($scfg)->[0], "$tmp/usr-local-bin/sfsmount",
    'and is mounted with it, with the same arguments');
install_leil_mount('usr-bin', 'sfsmount');
is($find->(), "$tmp/usr-bin/sfsmount", '/usr/bin/sfsmount comes before /usr/local/bin/sfsmount');
install_leil_mount('usr-local-bin');
is($find->(), "$tmp/usr-local-bin/leil-mount", '/usr/local/bin/leil-mount comes before sfsmount');
install_leil_mount('usr-bin');
is($find->(), "$tmp/usr-bin/leil-mount", '/usr/bin/leil-mount comes first');
ok(eval { $class->on_add_hook('one', $scfg); 1 }, 'the storage can be added') or diag($@);

# The command

is_deeply(
    $class->can('mount_command')->($scfg),
    [
        "$tmp/usr-bin/leil-mount",
        '-H', 'leil-master.example.com',
        '-P', 9500,
        '-S', '/proxmox',
        '-o', 'big_writes',
        '-o', 'cache=1',
        @limit,
        "$tmp/mnt/one",
    ],
    'leil-mount -H <master> -P <port> -S <subfolder> -o <option> <path>',
);
is_deeply(
    $class->can('mount_command')->({ path => '/mnt/pve/x' }),
    ["$tmp/usr-bin/leil-mount", '-P', 9421, @limit, '/mnt/pve/x'],
    'the port defaults to 9421, and only the limit of the read cache is passed unless set',
);
for my $bad (
    { lfsmaster => 'a;b' }, { lfsport => '1;2' }, { lfssubfolder => '/a b' }, { lfsoptions => 'a;b' },
    { lfsoptions => 'ro,NonEmpty' }, { lfsoptions => '-o DEBUG' }, { lfsoptions => 'SfsMaster=other' },
) {
    my ($key, $value) = $bad->%*;
    ok(!eval { $class->can('mount_command')->({ path => '/mnt/pve/x', $bad->%* }); 1 },
        "no command with $key '$value'");
}
# settings as version 0.1 accepted them give the same clean command
is_deeply(
    $class->can('mount_command')->({
        path => '/mnt/pve/x',
        lfsmaster => 'sfs_master_1.local',
        lfssubfolder => 'pve/',
        lfsoptions => '-o cacheexpirationtime=12000 -o x=1, y z=2',
    }),
    [
        "$tmp/usr-bin/leil-mount",
        '-H', 'sfs_master_1.local',
        '-P', 9421,
        '-S', '/pve',
        '-o', 'cacheexpirationtime=12000',
        '-o', 'x=1',
        '-o', 'y',
        '-o', 'z=2',
        @limit,
        '/mnt/pve/x',
    ],
    'settings of version 0.1: one "-o" per option, subfolder with a leading "/"',
);
for my $folder (sort keys %folders) {
    my $cmd = $class->can('mount_command')->({ path => '/mnt/pve/x', lfssubfolder => $folder });
    is_deeply($cmd, ["$tmp/usr-bin/leil-mount", '-P', 9421, '-S', $folders{$folder}, @limit, '/mnt/pve/x'],
        "-S for subfolder '$folder'");
}

# The limit of the read cache

for my $own ('readcachemaxsizepercentage=30', 'ro,ReadCacheMaxSizePercentage=30') {
    my $cmd = $class->can('mount_command')->({ path => '/mnt/pve/x', lfsoptions => $own });
    is(scalar(grep { m/^readcachemaxsizepercentage/i } @$cmd), 1, "'$own': there is no second limit");
    is((grep { m/^readcachemaxsizepercentage/i } @$cmd)[0] =~ s/.*=//r, 30, '... and it is the one of the storage');
}
{
    my $limited = ($class->can('mount_arguments')->({ path => '/mnt/pve/x' }))[1];
    my $own = ($class->can('mount_arguments')->({ path => '/mnt/pve/x', lfsoptions => 'readcachemaxsizepercentage=30' }))[1];
    isnt($own, $limited, 'the limit is a part of the checksum of the arguments');

    # an old client: the option is not in its help, or it has no help
    for my $old ("#!/bin/sh\necho '    -o readcachesize=N'\n", "#!/bin/sh\nexit 1\n") {
        write_file("$tmp/usr-bin/leil-mount", $old, 0755);
        my $cmd;
        my $warning = warnings_of(sub { $cmd = $class->can('mount_command')->({ path => '/mnt/pve/x' }) });
        is_deeply($cmd, ["$tmp/usr-bin/leil-mount", '-P', 9421, '/mnt/pve/x'], 'a client that does not know the option does not get it');
        like($warning, qr/^\Q$tmp\E\/usr-bin\/leil-mount does not know the option 'readcachemaxsizepercentage=10'\. Its read cache can take most of the memory/, '... and that is said');
    }
    install_leil_mount('usr-bin');
}

# The question to the mount, with the file system itself. One that does not
# answer needs a real mount: see t/proxmox/scenarios.
{
    my $probe = $class->can('probe_mount');
    is($probe->($tmp), 0, 'a directory answers');
    is($probe->("$tmp/no-such-directory"), POSIX::ENOENT(), 'one that does not exist answers with an error');
    is(waitpid(-1, POSIX::WNOHANG()), -1, 'no child is left behind');
}

{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUNTIME_DIR = $tmp;
    local $PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUN = "$bin/umount"; # any program
    is_deeply(
        [$class->can('scope_command')->('one', '/mnt/pve/leil-fs')],
        [
            "$bin/umount", '--quiet', '--collect', '--scope',
            '--unit=pve-leilfs-mnt-pve-leil\x2dfs.scope',
            "--description=LeilFS mount of Proxmox VE storage 'one' on /mnt/pve/leil-fs",
            '--property=After=network-online.target remote-fs-pre.target',
            '--property=Before=pve-guests.service pve-ha-lrm.service proxmox-backup.service'
                . ' proxmox-backup-proxy.service',
            '--',
        ],
        'with systemd, leil-mount runs in a scope of its own',
    );
}
is_deeply([$class->can('scope_command')->('one', '/mnt/pve/x')], [], 'and directly without systemd');

# Activation: mounts once

ok(!$class->status('one', $scfg, {}), 'not active before it is mounted');

ok(eval { $class->activate_storage('one', $scfg, {}); 1 }, 'activation') or diag($@);
is_deeply(
    [read_lines($mount_log)],
    ["-H leil-master.example.com -P 9500 -S /proxmox -o big_writes -o cache=1 @limit $tmp/mnt/one"],
    'leil-mount was run once, with the arguments of the storage',
);
ok(-d "$tmp/mnt/one/$_", "content directory $_ exists") for qw(images template/iso dump);
is((read_lines("$tmp/state/one"))[0], "$tmp/mnt/one", 'the mount is recorded');

my ($total, $avail, $used, $active) = $class->status('one', $scfg, {});
ok($active && $total > 0, 'active, with a size');

$class->activate_storage('one', $scfg, {}) for 1 .. 3;
is(scalar(read_lines($mount_log)), 1, 'further activations do not mount again');

# Several processes that find the storage unmounted at the same time
my $scfg2 = { $scfg->%*, path => "$tmp/mnt/two" };
delete $scfg2->@{qw(lfssubfolder lfsoptions lfsport)};
unlink($mount_log);
my @pids;
for (1 .. 5) {
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        my $ok = eval { $class->activate_storage('two', $scfg2, {}); 1 };
        POSIX::_exit($ok ? 0 : 1);
    }
    push @pids, $pid;
}
my $failed = 0;
for my $pid (@pids) {
    waitpid($pid, 0);
    $failed++ if $?;
}
is($failed, 0, 'five activations at the same time all succeed');
is_deeply(
    [read_lines($mount_log)],
    ["-H leil-master.example.com -P 9421 @limit $tmp/mnt/two"],
    '... and leil-mount ran once',
);
is(scalar(grep { m{ \Q$tmp\E/mnt/two } } read_lines($mounts_file)), 1, '... for one mount');

# leil-mount fails, or does not mount

write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\n${help}echo 'can not connect to master' >&2\nexit 1\n", 0755);
my $scfg3 = { $scfg2->%*, path => "$tmp/mnt/three" };
ok(!eval { $class->activate_storage('three', $scfg3, {}); 1 }, 'activation fails if leil-mount fails');
like($@, qr/^unable to mount storage 'three' on '\S+mnt\/three': leil-mount failed: can not connect to master$/,
    'the error has the message of leil-mount');
ok(!-e "$tmp/mnt/three/images", 'no content directory is created below an unmounted path');
ok(!-e "$tmp/state/three", 'and no mount is recorded');

# a password among the options is not repeated in messages
my $password_warning = warnings_of(sub {
    ok(
        !eval { $class->activate_storage('three', { $scfg3->%*, lfsoptions => 'sfspassword=Secret.1,ro' }, {}); 1 },
        'activation fails with a password among the options',
    );
});
my $activation_error = $@;
is($password_warning, "storage 'three': the password of the master is among its mount options, where every user of a node can read it. Move it in one step: 'pvesm set three --password --lfsoptions <the other options>', or '--delete lfsoptions' if there are no others\n",
    'a storage that has its password among the mount options is told once where it belongs');
$@ = $activation_error;
like($@, qr/^unable to mount storage 'three' on '\S+mnt\/three': leil-mount failed: can not connect to master$/,
    'the error names the failure');
unlike($@, qr/Secret|sfspassword/, '... without the command and its password');
ok(!eval { PVE::Storage::Custom::LeilFSPlugin::assert_valid_options('sfspassword=Secret.1,nonempty'); 1 },
    'a refused option next to a password is refused');
like($@, qr/^lfsoptions 'sfspassword=\*\*\*,nonempty' is not valid: the mount option 'nonempty' is not allowed/,
    '... and the message hides the password');
ok(!eval { PVE::Storage::Custom::LeilFSPlugin::parse_options('sfsmd5pass = 0123abcd, ro;'); 1 }, 'so does the message for an option that is not valid');
unlike($@, qr/0123abcd/, '... for sfsmd5pass');
ok(!eval { PVE::Storage::Custom::LeilFSPlugin::parse_options('XfsPassword=Secret.9 ro;'); 1 }, 'and for a password option under another prefix');
unlike($@, qr/Secret/, '... which is masked too');

# leil-mount does not finish in time: Proxmox VE names the whole command in
# its error for that, the plugin does not
write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\n${help}exec sleep 30\n", 0755);
{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::MOUNT_TIMEOUT = 1;
    my $started = time();
    ok(
        !eval { $class->activate_storage('three', { $scfg3->%*, lfsoptions => 'sfspassword=Secret.1,ro' }, {}); 1 },
        'activation fails if leil-mount does not finish in time',
    );
    is($@, "unable to mount storage 'three' on '$tmp/mnt/three': leil-mount did not finish within 1s\n",
        'the error says so');
    unlike($@, qr/Secret|sfspassword|command|leil-mount -H|usr-bin/, '... without the command and its password');
    ok(time() - $started < 10, '... after the time limit, not after leil-mount is done');
}
is($PVE::Storage::Custom::LeilFSPlugin::MOUNT_TIMEOUT, 20, 'leil-mount gets 20 seconds');

# leil-mount cannot be started at all
write_file("$tmp/usr-bin/leil-mount", "#!$tmp/no-such-interpreter\n", 0755);
ok(
    !eval { $class->activate_storage('three', { $scfg3->%*, lfsoptions => 'sfspassword=Secret.1,ro' }, {}); 1 },
    'activation fails if leil-mount cannot be run',
);
like($@, qr/^unable to mount storage 'three' on '\S+mnt\/three': leil-mount failed: /, 'the error says so');
unlike($@, qr/Secret|sfspassword|command '/, '... without the command and its password');

# leil-mount repeats its options in what it prints
write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\n${help}echo \"bad option: \$*\" >&2\necho 'usage: leil-mount ...' >&2\nexit 1\n", 0755);
ok(
    !eval { $class->activate_storage('three', { $scfg3->%*, lfsoptions => 'sfspassword=Secret.1,ro' }, {}); 1 },
    'activation fails if leil-mount complains about its options',
);
like($@, qr/ - bad option: .* -o sfspassword=\*\*\* -o ro /, 'the error has what leil-mount printed');
unlike($@, qr/Secret/, '... with the password masked');

write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\n${help}exit 0\n", 0755);
{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::MOUNT_WAIT = 1;
    ok(!eval { $class->activate_storage('three', $scfg3, {}); 1 }, 'or if nothing is mounted afterwards');
    like($@, qr/leil-mount exited without an error, but nothing is mounted/, 'with a clear error');
}
install_leil_mount('usr-bin');

# A mount point that is a symbolic link would be mounted again and again
make_path("$tmp/real");
symlink("$tmp/real", "$tmp/mnt/link") or die "symlink: $!";
unlink($mount_log);
ok(!eval { $class->activate_storage('link', { $scfg2->%*, path => "$tmp/mnt/link" }, {}); 1 },
    'a symbolic link is refused as mount point');
like($@, qr/symbolic link/, 'with a clear error');
ok(!-e $mount_log, 'and leil-mount is not run');

# Another file system on the mount point is left alone

my $scfg4 = { $scfg2->%*, path => "$tmp/mnt/four" };
make_path("$tmp/mnt/four");
write_file($mounts_file, join('', map { "$_\n" } read_lines($mounts_file), "server:/export $tmp/mnt/four nfs4 rw 0 0"));
unlink($mount_log, $umount_log);
ok(!eval { $class->activate_storage('four', $scfg4, {}); 1 }, 'no activation on a foreign mount');
like($@, qr/a file system of type 'nfs4' is mounted on '\S+four', which is not a mount of leil-mount/,
    'with a clear error');
ok(!$class->status('four', $scfg4, {}), 'the storage is not active');
ok(!eval { $class->deactivate_storage('four', $scfg4, {}); 1 }, 'and deactivation refuses too');
my $warning4 = warnings_of(sub { $class->on_delete_hook('four', $scfg4) });
like($warning4, qr/storage 'four': mount not removed on node .*'nfs4'/, 'removal warns');
ok(!-e $mount_log && !-e $umount_log, 'neither leil-mount nor umount was run');

# A storage of the configuration with a setting that this version refuses

unlink($mount_log);
my ($upgraded) = parse(<<"EOF");
leilfs: refused
	path $tmp/mnt/refused
	lfsmaster leil_master
	lfsoptions big_writes, NonEmpty

leilfs: garbled
	path $tmp/mnt/garbled
	lfsmaster master;reboot
	lfssubfolder ../../etc
EOF
my $scfg_refused = $upgraded->{ids}->{refused};
my $scfg_garbled = $upgraded->{ids}->{garbled};

ok(!eval { $class->activate_storage('refused', $scfg_refused, {}); 1 },
    'a storage with a refused mount option is not mounted');
like($@, qr/^unable to mount storage 'refused': lfsoptions 'big_writes, NonEmpty' is not valid: the mount option 'NonEmpty' is not allowed /,
    'the error names the storage and the option');
ok(!$class->status('refused', $scfg_refused, {}), 'the storage is not active');

is($class->check_connection('garbled', $scfg_garbled), 1,
    'a bad master is left to the activation, which has the better error');
ok(!eval { $class->activate_storage('garbled', $scfg_garbled, {}); 1 },
    'a storage with a bad master and subfolder is not mounted');
like($@, qr/^unable to mount storage 'garbled': lfsmaster 'master;reboot' is not a valid IP address or host name$/,
    'the error names the storage and the setting');
ok(!eval { $class->activate_storage('garbled', { $scfg_garbled->%*, lfsmaster => 'm' }, {}); 1 },
    '... and with the master corrected, the subfolder is reported');
like($@, qr/^unable to mount storage 'garbled': lfssubfolder '\.\.\/\.\.\/etc' is not valid/, 'by name');
ok(!-e $mount_log, 'leil-mount was not run for either');
ok(!-e "$tmp/mnt/refused" && !-e "$tmp/mnt/garbled", 'and no mount point was created');

# ... but if an earlier version has it mounted, the guests keep their storage
make_path("$tmp/mnt/refused");
write_file($mounts_file,
    join('', map { "$_\n" } read_lines($mounts_file), "sfs#leil_master:9421 $tmp/mnt/refused fuse rw 0 0"));
my $warning = warnings_of(sub {
    ok(eval { $class->activate_storage('refused', $scfg_refused, {}); 1 },
        'a mounted storage with a refused option stays active')
        or diag($@);
});
like($warning, qr/^storage 'refused': lfsoptions 'big_writes, NonEmpty' is not valid: the mount option 'NonEmpty' is not allowed .* - the storage stays mounted, but this node cannot mount it again, for example after a reboot, until the setting is corrected$/,
    'with a warning that says what will happen');
ok($class->status('refused', $scfg_refused, {}), 'it is active');
$warning = warnings_of(sub { $class->activate_storage('refused', $scfg_refused, {}) for 1 .. 3 });
is($warning, '', 'the warning is given once, not on every activation');
ok(!-e $mount_log, 'leil-mount was not run');
$warning = warnings_of(sub { $class->activate_storage('one', $scfg, {}) });
is($warning, '', 'and there is no such warning for a storage with good settings');

# With systemd: leil-mount runs in a scope, and a mount waits for the scope of
# an earlier mount to go away. Stand-ins for systemd-run and systemctl.

my $run_log = "$tmp/systemd-run.log";
my $ctl_log = "$tmp/systemctl.log";
my $unit_states = "$tmp/unit-states"; # one state per line, for one call of 'systemctl show' each
write_file("$bin/systemd-run", <<"EOF", 0755);
#!/bin/sh
echo "\$*" >> $run_log
while [ \$# -gt 0 ]; do arg=\$1; shift; [ "\$arg" = "--" ] && break; done
exec "\$@"
EOF
write_file("$bin/systemctl", <<"EOF", 0755);
#!/bin/sh
echo "\$*" >> $ctl_log
[ "\$1" = show ] || exit 0
if [ -e $tmp/unit-stuck ]; then echo active; exit 0; fi
state=\$(head -n 1 $unit_states 2>/dev/null)
if [ -n "\$state" ]; then sed -i 1d $unit_states; echo "\$state"; else echo inactive; fi
EOF
{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUNTIME_DIR = $tmp;
    local $PVE::Storage::Custom::LeilFSPlugin::SCOPE_WAIT = 2;

    my $path = "$tmp/mnt/five";
    my $scfg5 = { $scfg2->%*, path => $path };
    my $unit = $class->can('scope_unit_name')->($path);
    my $show = "show --property=ActiveState --value $unit";
    my $mount_line = "-H leil-master.example.com -P 9421 @limit $path";

    unlink($mount_log);
    ok(eval { $class->activate_storage('five', $scfg5, {}); 1 }, 'activation with systemd') or diag($@);
    is_deeply([read_lines($ctl_log)], [$show], 'the state of the scope was asked for');
    is_deeply(
        [read_lines($run_log)],
        [
            "--quiet --collect --scope --unit=$unit"
                . " --description=LeilFS mount of Proxmox VE storage 'five' on $path"
                . " --property=After=network-online.target remote-fs-pre.target"
                . " --property=Before=pve-guests.service pve-ha-lrm.service proxmox-backup.service"
                . " proxmox-backup-proxy.service"
                . " -- $tmp/usr-bin/leil-mount $mount_line",
        ],
        'leil-mount was started through systemd-run, in a scope named after the mount point',
    );
    is_deeply([read_lines($mount_log)], [$mount_line], 'and has mounted');

    # unmount and mount again at once: the scope is still on its way out
    $class->deactivate_storage('five', $scfg5, {});
    unlink($mount_log, $run_log, $ctl_log);
    write_file($unit_states, "active\ndeactivating\ndeactivating\n");
    ok(eval { $class->activate_storage('five', $scfg5, {}); 1 },
        'a mount right after an unmount waits for the old scope')
        or diag($@);
    is_deeply([read_lines($ctl_log)], [($show) x 4], 'until systemd says that it is gone');
    is(scalar(read_lines($run_log)), 1, 'then systemd-run is called, once');
    is_deeply([read_lines($mount_log)], [$mount_line], 'and the storage is mounted');

    # a scope that failed is cleared
    $class->deactivate_storage('five', $scfg5, {});
    unlink($mount_log, $run_log, $ctl_log);
    write_file($unit_states, "failed\n");
    ok(eval { $class->activate_storage('five', $scfg5, {}); 1 }, 'a failed scope does not stop the mount')
        or diag($@);
    is_deeply([read_lines($ctl_log)], [$show, "reset-failed $unit"], 'it is reset');
    is_deeply([read_lines($mount_log)], [$mount_line], 'and the storage is mounted');

    # a scope that keeps running is not stopped: it may serve open files
    $class->deactivate_storage('five', $scfg5, {});
    unlink($mount_log, $run_log, $ctl_log);
    write_file("$tmp/unit-stuck", '');
    my $started = time();
    ok(!eval { $class->activate_storage('five', $scfg5, {}); 1 }, 'a scope that keeps running stops the mount');
    like($@, qr/^unable to mount storage 'five' on '\Q$path\E': the process of an earlier mount is still running \(systemd unit '\Q$unit\E'\)\. If nothing uses that mount anymore, stop it with: systemctl stop '\Q$unit\E'$/,
        'with an error that names the unit and says what to do');
    cmp_ok(time() - $started, '<=', 6, 'after a short wait');
    ok(!-e $run_log && !-e $mount_log, 'neither systemd-run nor leil-mount was run');
    ok(!grep({ !m/^show / } read_lines($ctl_log)), 'and the scope was neither stopped nor reset');
    unlink("$tmp/unit-stuck");

    # systemctl gives no answer: systemd-run decides
    local $PVE::Storage::Custom::LeilFSPlugin::SYSTEMCTL = "$tmp/no-systemctl";
    ok(eval { $class->activate_storage('five', $scfg5, {}); 1 }, 'a mount does not depend on systemctl')
        or diag($@);
    $class->deactivate_storage('five', $scfg5, {});
}

# Deactivation

# unmounting waits for the lock that mounting holds
{
    my $lock = "$tmp/lock/pve-leilfs-" . Digest::SHA::sha1_hex("$tmp/mnt/two") . ".lock";
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        PVE::Tools::lock_file($lock, 5, sub { sleep(2) });
        POSIX::_exit(0);
    }
    select(undef, undef, undef, 0.5); # the child has the lock now
    my $started = Time::HiRes::time();
    my $mounted_before = $class->status('two', $scfg2, {}) ? 1 : 0;
    ok(-e $lock, 'another process holds the lock of the mount point');
    waitpid($pid, WNOHANG) == 0 or diag('the child was gone too early');
    unlink($umount_log);
    PVE::Storage::Custom::LeilFSPlugin::leilfs_unmount("$tmp/mnt/two");
    cmp_ok(Time::HiRes::time() - $started, '>', 1, 'an unmount waits until it is free');
    waitpid($pid, 0);
    $class->activate_storage('two', $scfg2, {}) if $mounted_before;
}

unlink($umount_log);
ok(eval { $class->deactivate_storage('two', $scfg2, {}); 1 }, 'deactivation') or diag($@);
is_deeply([read_lines($umount_log)], ["$tmp/mnt/two"], 'umount was run for the mount point');
ok(!-e "$tmp/state/two", 'the record of the mount is gone');
ok(!$class->status('two', $scfg2, {}), 'the storage is not active');
$class->deactivate_storage('two', $scfg2, {});
is(scalar(read_lines($umount_log)), 1, 'nothing to unmount the second time');

# Removal of the storage: unmount on this node

unlink($umount_log);
$storage_cfg = "leilfs: one\n\tpath $tmp/mnt/one\n\tlfsmaster leil-master.example.com\n";
$warning = warnings_of(sub { $class->on_delete_hook('one', $scfg) });
is($warning, '', 'removal without warnings');
is_deeply([read_lines($umount_log)], ["$tmp/mnt/one"], 'the removed storage is unmounted');
ok(!-e "$tmp/state/one", 'and its record is gone');

# ... but not while a guest keeps it busy, and without failing the removal
$class->activate_storage('one', $scfg, {});
write_file("$tmp/umount-fails", '');
$warning = warnings_of(sub {
    ok(eval { $class->on_delete_hook('one', $scfg); 1 }, 'a busy mount does not stop the removal');
});
like($warning, qr/storage 'one': mount not removed on node '\Q$node\E' - unable to unmount .*target is busy/,
    'it warns with the reason');
ok(-e "$tmp/state/one", 'the record stays, for the timer to try again');

# The timer: mounts of storages that are gone

my @log;
my $log = sub { push @log, $_[0] };
my $cleanup = $class->can('cleanup_stale_mounts');

$storage_cfg = '';
$cleanup->($log);
like($log[0], qr/storage 'one' is gone, but its mount is still there - .*target is busy/,
    'still busy: reported and kept');
ok(-e "$tmp/state/one", 'record kept');

unlink("$tmp/umount-fails");
@log = ();
$cfs_mounted = 0;
ok(!eval { $cleanup->($log); 1 }, 'nothing is done without the cluster file system');
$cfs_mounted = 1;
ok(-e "$tmp/state/one" && $class->status('one', $scfg, {}), 'the mount is untouched');

# a storage that still exists keeps its mount
$storage_cfg = "leilfs: one\n\tpath $tmp/mnt/one\n";
$cleanup->($log);
ok($class->status('one', $scfg, {}) && -e "$tmp/state/one", 'a configured storage stays mounted');
# ... also if another storage took over the mount point
$storage_cfg = "leilfs: renamed\n\tpath $tmp/mnt/one\n";
$cleanup->($log);
ok($class->status('one', $scfg, {}), 'a mount point used by another LeilFS storage stays mounted');
ok(!-e "$tmp/state/one", 'only the record of the removed storage goes');

# the storage is removed on another node: this node unmounts it
$class->activate_storage('one', $scfg, {});
$storage_cfg = "dir: unrelated\n\tpath /var/lib/unrelated\n";
unlink($umount_log);
@log = ();
$cleanup->($log);
is_deeply(\@log, ["unmounted '$tmp/mnt/one' of removed storage 'one'"], 'reported');
is_deeply([read_lines($umount_log)], ["$tmp/mnt/one"], 'unmounted');
ok(!-e "$tmp/state/one", 'record gone');

# files in the state directory that are not ours, or hold nonsense
write_file("$tmp/state/.hidden", "/etc\n");
write_file("$tmp/state/bad id", "/etc\n");
write_file("$tmp/state/nonsense", "/etc;reboot\n");
write_file("$tmp/state/system", "/etc\n");
unlink($umount_log);
$cleanup->($log);
ok(!-e $umount_log, 'no unmount for unexpected files');
ok(!-e "$tmp/state/nonsense" && !-e "$tmp/state/system", 'records with bad paths are dropped');

# Connection check

$master_answers = undef;
is($class->check_connection('x', { path => '/mnt/pve/x' }), 1, 'no check without lfsmaster');
my $listener = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1', LocalPort => 0)
    or die "listen: $!";
my $port = $listener->sockport();
ok($class->check_connection('x', { lfsmaster => '127.0.0.1', lfsport => $port }),
    'a master that listens is online');
close($listener);
ok(!$class->check_connection('x', { lfsmaster => '127.0.0.1', lfsport => $port }),
    'a master that does not is offline');

# Version 0.3
#
# The rest of this file is about what version 0.3 added. It starts from a
# clean slate: leil-mount in /usr/bin, nothing mounted, no storage configured.

$master_answers = 1;
unlink(glob("$tmp/usr-bin/*"), glob("$tmp/usr-local-bin/*"), glob("$tmp/state/*"), "$tmp/umount-fails");
install_leil_mount('usr-bin');
write_file($mounts_file, "/dev/sda1 / ext4 rw 0 0\n");
$storage_cfg = '';

# umount as before, and with -l, which also works on a mount in use
write_file("$bin/umount", <<"EOF", 0755);
#!/bin/sh
echo "\$*" >> $umount_log
lazy=0
if [ "\$1" = "-l" ]; then lazy=1; shift; fi
if [ -e $tmp/umount-fails ] && [ \$lazy = 0 ]; then echo "umount: \$1: target is busy." >&2; exit 32; fi
grep -v " \$1 fuse " $mounts_file > $mounts_file.new
mv $mounts_file.new $mounts_file
EOF

# The leil tool: logs its arguments, copies for makesnapshot, prints the
# contents of a file for repquota, and fails on request.
my $leil_log = "$tmp/leil.log";
my $fake_leil = <<"EOF";
#!/bin/sh
echo "\$*" >> $leil_log
if [ -e $tmp/leil-fails ]; then echo "leil: permission denied" >&2; exit 1; fi
if [ -e $tmp/leil-hangs ]; then exec sleep 30; fi
case "\$1" in
    makesnapshot)
        shift
        overwrite=0
        if [ "\$1" = "-o" ]; then overwrite=1; shift; fi
        if [ -e "\$2" ] && [ \$overwrite = 0 ] || [ -e $tmp/leil-refuses ]; then
            printf 'Creating snapshot: %s -> %s ...\\nSnapshot %s -> %s:\\n returned error status 5: File exists\\n' "\$1" "\$2" "\$1" "\$2"
            exit 255
        fi
        cp -p "\$1" "\$2.tmp" && mv "\$2.tmp" "\$2"
        ;;
    repquota)
        if [ -e $tmp/quota-output ]; then cat $tmp/quota-output; fi
        ;;
    dirinfo)
        if [ -e $tmp/dirinfo-output ]; then cat $tmp/dirinfo-output; exit; fi
        printf '%s:\\n inodes:   1\\n length:   1073741824\\n size:   67113984\\n realsize:   134227968\\n' "\$2"
        ;;
esac
EOF
sub install_leil {
    my ($dir, $name) = @_;
    write_file("$tmp/$dir/" . ($name // 'leil'), $fake_leil, 0755);
}
sub count_lines {
    my @lines = read_lines(@_);
    return scalar(@lines);
}
sub leil_calls {
    my @lines = read_lines($leil_log);
    unlink($leil_log);
    return \@lines;
}
sub settings_of {
    my ($storeid, %settings) = @_;
    return {
        type => 'leilfs',
        path => "$tmp/mnt/$storeid",
        lfsmaster => 'leil-master.example.com',
        content => { images => 1, backup => 1, iso => 1 },
        %settings,
    };
}

my $plugin_pkg = 'PVE::Storage::Custom::LeilFSPlugin';
my $find_tool = $class->can('find_leil_tool');

# The leil tool is looked up like the mount program

{
    no warnings 'once';
    is_deeply(
        [map { s/^\Q$tmp\E\///r } @PVE::Storage::Custom::LeilFSPlugin::LEIL_TOOL_PATHS],
        [qw(usr-bin/leil usr-local-bin/leil)],
        'the tool is looked up in /usr/bin first, then in /usr/local/bin',
    );
}
ok(!eval { $find_tool->('for a test'); 1 }, 'no tool');
like($@, qr/^the LeilFS tool 'leil' is not installed on node '\Q$node\E' \(looked for \S+usr-bin\/leil and \S+usr-local-bin\/leil\)\. It is needed for a test\.$/,
    'the error says where it was looked for, and what for');
install_leil('usr-local-bin');
is($find_tool->('x'), "$tmp/usr-local-bin/leil", 'the tool in /usr/local/bin is found');
install_leil('usr-bin');
is($find_tool->('x'), "$tmp/usr-bin/leil", 'the one in /usr/bin comes first');
unlink("$tmp/usr-local-bin/leil");

# More refused mount options

for my $option (qw(sfscfgfile=/etc/passwd SfsCfgFile=/tmp/x askpassword AskPassword)) {
    ok(!eval { $class->on_add_hook('opt', settings_of('opt', lfsoptions => "ro,$option")); 1 },
        "add: the option '$option' is refused");
    like($@, qr/the mount option '\w+' is not allowed \(not allowed are askpassword, debug, fsname, nonempty, sfscfgfile, sfsdebug, sfsdelayedinit, sfsmaster, sfsmeta, sfsport, sfssubfolder, subtype, in upper or lower case\)$/,
        '... by name');
    ok(!eval { $class->on_update_hook('opt', { lfsoptions => $option }); 1 }, "update: also");
}
ok(!eval { $class->on_add_hook('opt', settings_of('opt', lfsoptions => 'nofail')); 1 }, 'add: nofail is refused');
ok(!eval { $class->on_update_hook('opt', { lfsoptions => 'nofail' }); 1 }, 'update: also');
ok(!eval { $class->activate_storage('opt', settings_of('opt', lfsoptions => 'nofail'), {}); 1 },
    'a storage that has nofail from an earlier version is not mounted');
like($@, qr/^unable to mount storage 'opt': lfsoptions 'nofail' is not valid: 'nofail' is an option for \/etc\/fstab, .* Leave it out: /,
    '... and the log says what to do');
ok(!eval { $class->activate_storage('opt', settings_of('opt', lfsoptions => 'sfscfgfile=/root/x'), {}); 1 },
    'a storage that has such an option from an earlier version is not mounted');
like($@, qr/^unable to mount storage 'opt': lfsoptions 'sfscfgfile=\/root\/x' is not valid: the mount option 'sfscfgfile' is not allowed/,
    '... with the reason');

# The password

my $valid_password = $class->can('assert_valid_password');
ok(eval { $valid_password->($_); 1 }, "password '$_' is valid")
    for 'a', 'Secret.1', 'p@ss:w0rd/+-_%', 'a=b!c?d*e^f~g$h&i(j)k[l]m{n}o<p>q|r;s', 'x' x 256;
for my $bad ('', 'two words', "tab\there", "line\nbreak", 'comma,separated', 'hash#mark', 'quo"te', "quo'te", 'back\\slash', "caf\x{e9}", 'x' x 257) {
    ok(!eval { $valid_password->($bad); 1 }, 'a password with a character that is not allowed is refused');
    unlike($@, qr/\Q$bad\E/, '... and not repeated in the error') if length($bad) > 3;
}

my $pw_file = "$tmp/priv/storage/secret.pw";
my $secret = settings_of('secret');
ok(eval { $class->on_add_hook('secret', $secret, password => 'Secret.1'); 1 }, 'add with a password') or diag($@);
is_deeply([read_lines($pw_file)], ['sfspassword=Secret.1'], 'the password is in its file, as an option for leil-mount');
is((stat($pw_file))[2] & 07777, 0600, '... which only root can read');
is($class->can('credentials_file')->('secret'), $pw_file, 'credentials_file() names it');
ok(!eval { $class->can('credentials_file')->('../x'); 1 }, '... and only for the ID of a storage');

is_deeply(
    $class->can('mount_command')->($secret, 'secret'),
    ["$tmp/usr-bin/leil-mount", '-H', 'leil-master.example.com', '-P', 9421, '-c', $pw_file, @limit, "$tmp/mnt/secret"],
    'leil-mount gets the file with -c, not the password',
);
is_deeply(
    $class->can('mount_command')->($secret),
    ["$tmp/usr-bin/leil-mount", '-H', 'leil-master.example.com', '-P', 9421, @limit, "$tmp/mnt/secret"],
    'without the ID of a storage there is no password',
);
my $mount_arguments = $class->can('mount_arguments');
my (undef, $signature1) = $mount_arguments->($secret, 'secret');
like($signature1, qr/^[0-9a-f]{40}$/, 'the arguments have a checksum');

ok(eval { $class->on_update_hook('secret', { content => { images => 1 } }); 1 }, 'update of another setting');
ok(-e $pw_file, 'keeps the password');
ok(eval { $class->on_update_hook('secret', {}, password => 'Other/2'); 1 }, 'update of the password') or diag($@);
is_deeply([read_lines($pw_file)], ['sfspassword=Other/2'], 'the file has the new one');
my (undef, $signature2) = $mount_arguments->($secret, 'secret');
isnt($signature2, $signature1, 'a new password changes the checksum of the arguments');

ok(!eval { $class->on_update_hook('secret', {}, password => 'not valid'); 1 }, 'a password that is not valid is refused');
unlike($@, qr/not valid'|sfspassword/, '... without repeating it');
is_deeply([read_lines($pw_file)], ['sfspassword=Other/2'], '... and the old one stays');
ok(!eval { $class->on_add_hook('other', settings_of('other', lfsoptions => 'nonempty'), password => 'Secret.1'); 1 },
    'a storage that is refused');
ok(!-e "$tmp/priv/storage/other.pw", '... leaves no password behind');

# a password both ways
my $both = settings_of('secret', lfsoptions => 'ro,SfsPassword=abc');
ok(!eval { $mount_arguments->($both, 'secret'); 1 }, 'a password and sfspassword among the options');
like($@, qr/^the storage has a password, and 'SfsPassword' among its mount options - remove one of them$/,
    'are refused with the reason');
unlike($@, qr/abc/, '... without the value');

# the file was changed by hand
write_file($pw_file, "sfspassword=Other/2\nnonempty\n", 0600);
ok(!eval { $mount_arguments->($secret, 'secret'); 1 }, 'a password file with more than the password');
like($@, qr/^the password file '\Q$pw_file\E' has unexpected contents - set the password again with: pvesm set secret --password$/,
    'is not used');
unlike($@, qr/Other|nonempty/, '... and not repeated');
ok(!eval { $class->activate_storage('secret', $secret, {}); 1 }, 'the storage is not mounted with it');
like($@, qr/^unable to mount storage 'secret': the password file /, '... and says why');

ok(eval { $class->on_update_hook('secret', {}, password => undef); 1 }, 'removal of the password') or diag($@);
ok(!-e $pw_file, 'removes the file');
ok(eval { $class->on_update_hook('secret', {}, password => undef); 1 }, '... also if there is none');

$class->on_add_hook('secret', $secret, password => 'Secret.1');
ok(eval { $class->on_add_hook('secret', $secret); 1 }, 'a new storage without a password');
ok(!-e $pw_file, 'does not inherit the one of an earlier storage with its name');
$class->on_add_hook('secret', $secret, password => 'Secret.1');
$storage_cfg = "leilfs: secret\n\tpath $tmp/mnt/secret\n";
unlink($mount_log);
ok(eval { $class->activate_storage('secret', $secret, {}); 1 }, 'activation with a password') or diag($@);
is_deeply([read_lines($mount_log)], ["-H leil-master.example.com -P 9421 -c $pw_file @limit $tmp/mnt/secret"],
    'mounts with the password file');
warnings_of(sub { $class->on_delete_hook('secret', $secret) });
ok(!-e $pw_file, 'removal of the storage removes its password');
$storage_cfg = '';

# A change of the master is not checked against the network: no node mounts
# with it before the administrator says so

$storage_cfg = "leilfs: moved\n\tpath $tmp/mnt/moved\n\tlfsmaster old-master.example.com\n\tlfsport 9500\n";
$master_answers = 0;
ok(eval { $class->on_update_hook('moved', { lfsmaster => 'new-master.example.com', lfsport => 9600 }); 1 },
    'a new master and port are accepted without asking the network') or diag($@);
$master_answers = 1;
$storage_cfg = '';

# The password does not go into the mount options of a storage that is added or changed

for my $options ('sfspassword=Secret.1', 'ro,SfsMd5Pass=0123abcd', '-o ro -o xfspassword=Secret.1') {
    ok(!eval { $class->on_add_hook('pwopt', settings_of('pwopt', lfsoptions => $options)); 1 },
        'add: a password among the mount options is refused');
    like($@, qr/^lfsoptions: the mount option '\w+' is not accepted for a storage that is added or changed\. Set the password of the master with the setting 'password' instead, where it is not readable for every user of a node, and take the option out in the same step: pvesm set <ID> --password --lfsoptions <the other options>, or --delete lfsoptions if there are no others\.$/,
        '... with what to do instead, in one step');
    unlike($@, qr/Secret|0123abcd/, '... and without the password');
    ok(!eval { $class->on_update_hook('pwopt', { lfsoptions => $options }); 1 }, 'update: also');
}
ok(eval { $class->on_update_hook('pwopt', { content => { images => 1 } }); 1 },
    'other settings of a storage that has one can still be changed');

# sfsdonotrememberpassword is a switch of leil-mount, not a password
for my $options ('sfsdonotrememberpassword', 'ro,SfsDoNotRememberPassword') {
    ok(eval { $class->on_add_hook('pwopt', settings_of('pwopt', lfsoptions => $options)); 1 },
        "add: '$options' is accepted") or diag($@);
    ok(eval { $class->on_update_hook('pwopt', { lfsoptions => $options }); 1 }, 'update: also') or diag($@);
}
$class->on_update_hook('pwopt', {}, password => 'Secret.1');
is_deeply(
    $class->can('mount_command')->(settings_of('pwopt', lfsoptions => 'sfsdonotrememberpassword'), 'pwopt'),
    ["$tmp/usr-bin/leil-mount", '-H', 'leil-master.example.com', '-P', 9421, '-c', "$tmp/priv/storage/pwopt.pw", '-o', 'sfsdonotrememberpassword', @limit, "$tmp/mnt/pwopt"],
    'it goes together with the setting password',
);
$class->on_update_hook('pwopt', {}, password => undef);
$warning = warnings_of(sub { $class->activate_storage('pwopt', settings_of('pwopt', lfsoptions => 'sfsdonotrememberpassword'), {}) });
is($warning, '', 'and a storage that has it is not told to move a password');
$class->deactivate_storage('pwopt', settings_of('pwopt'), {});
is($class->can('assert_valid_options')->('sfsdonotrememberpassword=1') ? 1 : 0, 1, 'with a value it is still not taken for a password');

# moving the password in one step, as the messages say
ok(eval { $class->on_update_hook('pwopt', { lfsoptions => 'ro' }, password => 'Secret.1'); 1 },
    'password and the other options in one change are accepted') or diag($@);
ok(eval { $mount_arguments->(settings_of('pwopt', lfsoptions => 'ro'), 'pwopt'); 1 }, '... and can be mounted') or diag($@);
$class->on_update_hook('pwopt', {}, password => undef);
my $old_password = settings_of('pwopt', lfsoptions => 'sfspassword=Secret.1,ro');
my $change = sub {
    my ($update, $delete, $sensitive, $scfg) = @_;
    return eval { $class->on_update_hook_full('pwopt', $scfg // $old_password, $update, $delete, $sensitive); 1 };
};
ok(!$change->({}, undef, { password => 'Secret.1' }), 'only the password, with the option still there, is refused');
like($@, qr/^the storage has 'sfspassword' among its mount options, and with a password in both places it cannot be mounted\. Move it in one step: 'pvesm set pwopt --password --lfsoptions <the other options>', or '--delete lfsoptions' if there are no others$/,
    '... with the whole command');
unlike($@, qr/Secret/, '... and without the password');
ok(!-e "$tmp/priv/storage/pwopt.pw", '... and nothing is stored');
ok(!$change->({ lfsport => 9500 }, ['lfsquota'], { password => 'Secret.1' }), '... also together with other settings');
ok($change->({ lfsoptions => 'ro' }, undef, { password => 'Secret.1' }), 'with the other options, it is accepted') or diag($@);
ok($change->({}, undef, { password => undef }), 'the password can be taken out while the option is there') or diag($@);
ok($change->({}, ['lfsoptions'], { password => 'Secret.1' }), 'and it is accepted without any options') or diag($@);
ok($change->({}, undef, { password => 'Secret.2' }, settings_of('pwopt', lfsoptions => 'ro')), 'a new password for a storage without the option') or diag($@);
ok($change->({ content => { images => 1 } }, undef, {}), 'other settings can be changed while the option is there') or diag($@);
$class->on_update_hook('pwopt', {}, password => undef);
ok(eval { $class->can('assert_valid_options')->('sfspassword=Secret.1,ro'); 1 },
    'and a storage that has one from an earlier version can still be mounted');

# Goals and trash time: the settings

my $parse_goals = $class->can('parse_goals');
is_deeply($parse_goals->('ec_4_2'), { default => 'ec_4_2' }, 'one goal is the default');
is_deeply($parse_goals->('3'), { default => '3' }, 'a goal can be a number');
is_deeply(
    $parse_goals->('default=2,backup=ec_8_2,iso=1'),
    { default => '2', backup => 'ec_8_2', iso => '1' },
    'goals by content type',
);
is_deeply($parse_goals->('2,images=3'), { default => '2', images => '3' }, 'a default and one for images');
for my $bad ('', ',', '2,', 'a b', 'ec-4-2', 'x' x 33, 'rootdir=2', 'none=2', 'backup=', '=2', '2,3', 'backup=2,backup=3', '-r', 'a;b', "2\n3", 'images=2=3') {
    ok(!eval { $parse_goals->($bad); 1 }, "lfsgoal '" . ($bad =~ s/\n/\\n/r) . "' is refused");
    like($@, qr/^lfsgoal '.*' is not valid: /, '... with a reason');
    ok(!eval { $class->on_add_hook('goal', settings_of('goal', lfsgoal => $bad)); 1 }, '... when a storage is added');
    ok(!eval { $class->on_update_hook('goal', { lfsgoal => $bad }); 1 }, '... and when it is changed');
}
my $valid_trashtime = $class->can('assert_valid_trashtime');
is($valid_trashtime->($_), $_, "lfstrashtime $_ is valid") for 0, 1, 86400, 4294967295;
ok(!eval { $valid_trashtime->($_); 1 }, "lfstrashtime '$_' is refused") for '', '-1', '1.5', '01', '4294967296', '1+', '60;', ' 60';

# the tool has to be there for the settings that need it
unlink("$tmp/usr-bin/leil");
for my $setting ([lfsgoal => '2'], [lfstrashtime => 0], [lfsquota => 1], [lfssnapshots => 1]) {
    my ($key, $value) = @$setting;
    ok(!eval { $class->on_add_hook('goal', settings_of('goal', $key => $value)); 1 }, "add: $key needs the leil tool");
    like($@, qr/^the LeilFS tool 'leil' is not installed on node '\Q$node\E' .* It is needed .* \($key\)\.$/, '... and says so');
    ok(!eval { $class->on_update_hook('goal', { $key => $value }); 1 }, "update: $key needs it too");
    ok(eval { $class->on_add_hook('goal', settings_of('goal', $key => $value, nodes => { 'another-node' => 1 })); 1 },
        '... but not on a node that does not use the storage');
}
ok(eval { $class->on_add_hook('goal', settings_of('goal', lfsquota => 0, lfssnapshots => 0)); 1 },
    'settings that are switched off do not need it');
install_leil('usr-bin');

# Goals and trash time: on the storage

my $goal = settings_of('goal', lfsgoal => 'default=2,backup=ec_8_2', lfstrashtime => 3600, content => { images => 1, rootdir => 1, backup => 1, iso => 1 });
my $goal_dir = "$tmp/mnt/goal";
make_path("$goal_dir/images/100", "$goal_dir/images/101", "$goal_dir/images/not-a-guest");
unlink($leil_log);
$warning = warnings_of(sub {
    ok(eval { $class->activate_storage('goal', $goal, {}); 1 }, 'activation of a storage with goals') or diag($@);
});
is($warning, '', 'without warnings');
my $expected_dirs = join(' ', map { "$goal_dir$_" } '', qw(/dump /images /images/100 /images/101 /template/iso));
is_deeply(
    leil_calls(),
    [
        "setgoal 2 " . join(' ', map { "$goal_dir$_" } '', qw(/images /images/100 /images/101 /template/iso)),
        "setgoal ec_8_2 $goal_dir/dump",
        "settrashtime 3600 $expected_dirs",
    ],
    'goals and trash time are set on the mount point, the content directories and the directories of the guests',
);
like((read_lines("$tmp/state/goal"))[2] // '', qr/^[0-9a-f]{40}$/, 'that is recorded');
$class->activate_storage('goal', $goal, {}) for 1 .. 3;
is_deeply(leil_calls(), [], 'and not done again by later activations');

$goal->{lfsgoal} = '3';
$class->activate_storage('goal', $goal, {});
is_deeply(
    leil_calls(),
    ["setgoal 3 $expected_dirs", "settrashtime 3600 $expected_dirs"],
    'a changed goal is set',
);
delete $goal->{lfstrashtime};
$class->activate_storage('goal', $goal, {});
is_deeply(leil_calls(), ["setgoal 3 $expected_dirs"], 'without a trash time, only the goal is set');
$goal->{content} = { images => 1 };
$class->activate_storage('goal', $goal, {});
is_deeply(
    leil_calls(),
    ["setgoal 3 " . join(' ', map { "$goal_dir$_" } '', qw(/images /images/100 /images/101))],
    'other content types change the directories',
);

# it fails: the storage works, says so once, and the node tries again later
write_file("$tmp/leil-fails", '');
$goal->{lfsgoal} = '4';
$warning = warnings_of(sub {
    ok(eval { $class->activate_storage('goal', $goal, {}); 1 }, 'the storage is active though its goal could not be set');
    $class->activate_storage('goal', $goal, {});
});
is($warning, "storage 'goal': goal or trash time not set, new files get the ones of LeilFS - leil setgoal failed: leil: permission denied\n",
    'one warning with the reason');
is(scalar(leil_calls()->@*), 1, 'and one attempt within the retry interval');
unlink("$tmp/leil-fails");
{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::RETRY_INTERVAL = 0;
    $class->activate_storage('goal', $goal, {});
}
is(scalar(leil_calls()->@*), 1, 'after the interval it is tried again');
$class->activate_storage('goal', $goal, {});
is_deeply(leil_calls(), [], '... and done');

# a link in place of a content directory is not followed
rmdir("$goal_dir/images/not-a-guest");
symlink('/etc', "$goal_dir/images/102");
$goal->{lfsgoal} = '5';
$class->activate_storage('goal', $goal, {});
unlike(join("\n", leil_calls()->@*), qr{/images/102}, 'a symbolic link among the directories of the guests is left out');
unlink("$goal_dir/images/102");
$class->deactivate_storage('goal', $goal, {});

# The size of the storage from the quota of its folder

my $quota = settings_of('quota', lfsquota => 1);
$class->activate_storage('quota', $quota, {});
my @df = $class->status('quota', { $quota->%*, lfsquota => 0 }, {});
is_deeply(leil_calls(), [], 'without lfsquota, the quota is not asked for');

write_file("$tmp/quota-output", <<"EOF");
# User/Group ID/Directory; Bytes: current usage, soft limit, hard limit; Inodes: current usage, soft limit, hard limit;
User        1000 --                    0                    0           4444444444                    0                    0                    0 
Directory $tmp/mnt/quota/images -- 5 0 4096 1 0 0
Directory $tmp/mnt/quota-2/ -- 6 0 8192 1 0 0
Directory $tmp/mnt/quota/ -- 1073741824 0 10737418240 12 0 0
EOF
my @quota_status = $class->status('quota', $quota, {});
is_deeply(leil_calls(), ["repquota -n -a $tmp/mnt/quota"], 'with lfsquota, leil repquota is asked for the quotas');
my $ten_gib = 10 * 1024 * 1024 * 1024;
is($quota_status[0], $ten_gib, 'the size is the hard limit of the quota of the mounted folder, not of another one');
is($quota_status[2], 1024 * 1024 * 1024, 'used is what the quota counts');
my $gib = 1024 * 1024 * 1024;
ok($quota_status[1] > 0 && $quota_status[1] <= 9 * $gib, 'free is the rest of the quota at most');
is($quota_status[3], 1, 'the storage is active');
$class->status('quota', $quota, {}) for 1 .. 3;
is_deeply(leil_calls(), [], 'the quota is remembered for a while');

{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::QUOTA_CACHE_TIME = 0;

    write_file("$tmp/quota-output", "Directory $tmp/mnt/quota +- 21474836480 0 10737418240 12 0 0\n");
    @quota_status = $class->status('quota', $quota, {});
    is_deeply([@quota_status[0 .. 2]], [$ten_gib, 0, $ten_gib], 'a folder over its quota is full');

    my $pib = 1024 * 1024 * $gib;
    write_file("$tmp/quota-output", "Directory $tmp/mnt/quota -- 0 0 $pib 0 0 0\n");
    @quota_status = $class->status('quota', $quota, {});
    is($quota_status[0], $pib, 'a quota larger than the file system is still the size');
    ok($quota_status[1] < $pib && abs($quota_status[1] - $df[1]) < $gib, '... but no more is free than the file system has free');

    write_file("$tmp/quota-output", "Directory $tmp/mnt/quota -- 1073741824 0 0 12 0 0\n");
    $warning = warnings_of(sub { @quota_status = $class->status('quota', $quota, {}) });
    is($quota_status[0], $df[0], 'without a hard limit, the size is the one of the file system');
    is($warning, '', '... which is no reason for a warning');

    write_file("$tmp/quota-output", "Directory $tmp/mnt/quota/images -- 5 0 4096 1 0 0\nDirectory $tmp/mnt -- 5 0 4096 1 0 0\nUser 1000 -- 5 0 4096 1 0 0\n");
    $warning = warnings_of(sub { @quota_status = $class->status('quota', $quota, {}) });
    is_deeply([$quota_status[0], $warning], [$df[0], ''], 'so it is if only other folders and users have a quota');

    unlink("$tmp/quota-output");
    $warning = warnings_of(sub { @quota_status = $class->status('quota', $quota, {}) });
    is_deeply([$quota_status[0], $warning], [$df[0], ''], '... and if the tool prints nothing');

    # the tool prints the path without symbolic links
    make_path("$tmp/real-mnt/linked");
    symlink("$tmp/real-mnt", "$tmp/link-mnt");
    write_file("$tmp/quota-output", "Directory $tmp/real-mnt/linked/ -- 1024 0 4096 12 0 0\n");
    is_deeply(PVE::Storage::Custom::LeilFSPlugin::directory_quota("$tmp/link-mnt/linked"), { used => 1024, hard => 4096 },
        'a mount point below a symbolic link is found, too');

    write_file("$tmp/quota-output", "Directory $tmp/mnt/quota -- 1073741824 - 10737418240 12 - -\n");
    @quota_status = $class->status('quota', $quota, {});
    is($quota_status[0], $ten_gib, "limits that are not set can be '-'");
    write_file("$tmp/quota-output", "Directory $tmp/mnt/quota -- 1073741824 - - 12 - -\n");
    $warning = warnings_of(sub { @quota_status = $class->status('quota', $quota, {}) });
    is_deeply([$quota_status[0], $warning], [$df[0], ''], "... and '-' as hard limit is no quota");

    write_file("$tmp/quota-output", "Directory $tmp/mnt/quota -- 1.0GiB 0 10GiB 12 0 0\n");
    $warning = warnings_of(sub {
        @quota_status = $class->status('quota', $quota, {});
        $class->status('quota', $quota, {});
    });
    is($quota_status[0], $df[0], 'output that is not understood is not used');
    is($warning, "storage 'quota': reporting the size of the whole file system instead of the quota - the output of 'leil repquota' was not understood: 'Directory $tmp/mnt/quota -- 1.0GiB 0 10GiB 12 0 0'\n",
        '... and reported once');

    write_file("$tmp/leil-fails", '');
    $warning = warnings_of(sub { @quota_status = $class->status('quota', $quota, {}) });
    is($quota_status[0], $df[0], 'a tool that fails does not take the storage offline');
    like($warning, qr/instead of the quota - leil repquota failed: leil: permission denied$/, '... and is reported');
    unlink("$tmp/leil-fails");

    # the tool does not answer: pvestatd must not wait long for it
    write_file("$tmp/leil-hangs", '');
    my $asked = time();
    $warning = warnings_of(sub { @quota_status = $class->status('quota', $quota, {}) });
    is($quota_status[0], $df[0], 'a tool that does not answer does not take the storage offline either');
    is($warning, "storage 'quota': reporting the size of the whole file system instead of the quota - leil repquota did not finish within 5s\n",
        '... and is reported, without the command');
    ok(time() - $asked < 15, '... after five seconds');
    unlink("$tmp/leil-hangs");
}
leil_calls();
$class->deactivate_storage('quota', $quota, {});

# A storage that is mounted with other settings than it has now

# the lines of 'pve-leilfs status' for a storage
my $report = sub {
    my ($storeid, $scfg) = @_;
    return [map { "$_->[0]: $_->[1]" } $class->diagnose($storeid, $scfg)->@*];
};

my $changed = settings_of('changed', lfsoptions => 'big_writes');
my $changed_cfg = sub {
    return "leilfs: changed\n\tpath $tmp/mnt/changed\n\tlfsmaster leil-master.example.com\n";
};
$storage_cfg = $changed_cfg->();
unlink($mount_log, $umount_log);
$class->activate_storage('changed', $changed, {});
my @record = read_lines("$tmp/state/changed");
is($record[0], "$tmp/mnt/changed", 'the record of a mount has the mount point');
{
    my $umask = umask(0);
    $class->deactivate_storage('changed', $changed, {});
    rename("$tmp/state", "$tmp/state-before");
    $class->activate_storage('changed', $changed, {});
    is_deeply([map { sprintf('%04o', (stat($_))[2] & 07777) } "$tmp/state", "$tmp/state/changed"], ['0755', '0644'], 'only root can write the records, whatever the umask is');
    umask($umask);
    unlink($mount_log, $umount_log);
    $class->deactivate_storage('changed', $changed, {});
    $class->activate_storage('changed', $changed, {});
    unlink($umount_log);
}
is($record[1], ($mount_arguments->($changed, 'changed'))[1], '... and the checksum of the arguments');

$warning = warnings_of(sub { $class->activate_storage('changed', $changed, {}) for 1 .. 3 });
is_deeply([$warning, count_lines($mount_log), count_lines($umount_log)], ['', 1, 0],
    'nothing happens while the settings stay');

# settings that do not change the mount
$warning = warnings_of(sub { $class->activate_storage('changed', { $changed->%*, content => { images => 1 }, lfsquota => 1 }, {}) });
is($warning, '', 'other settings are not reported');

# the plugin never takes a mount away by itself: it says once what to do
$changed->{lfsoptions} = 'big_writes,cacheexpirationtime=0';
$changed->{lfsport} = 9500;
$warning = warnings_of(sub {
    ok(eval { $class->activate_storage('changed', $changed, {}); 1 }, 'activation after the settings changed') or diag($@);
    $class->activate_storage('changed', $changed, {}) for 1 .. 3;
});
is($warning, "storage 'changed': its settings changed since it was mounted on node '$node'. The mount keeps the earlier ones until the storage is mounted again: run 'pve-leilfs remount changed' on this node when no guest on it uses the storage, or reboot the node\n",
    'says once that the mount keeps the earlier settings, and how to change that');
is_deeply([count_lines($mount_log), count_lines($umount_log)], [1, 0], 'and neither unmounts nor mounts');
is((read_lines("$tmp/state/changed"))[1], $record[1], 'the record still has what it was mounted with');
ok($class->status('changed', $changed, {}), 'the storage is active');

# pve-leilfs remount: the administrator mounts it again
my $remount = sub { return $class->remount('changed', $_[0] // $changed) };
unlink($mount_log, $umount_log);
is(eval { $remount->() }, 1, 'remount of a storage that nothing uses') or diag($@);
is_deeply([read_lines($umount_log)], ["$tmp/mnt/changed"], 'unmounts, with a plain umount');
is_deeply([read_lines($mount_log)], ["-H leil-master.example.com -P 9500 -o big_writes -o cacheexpirationtime=0 @limit $tmp/mnt/changed"],
    'and mounts with the new settings');
is((read_lines("$tmp/state/changed"))[1], ($mount_arguments->($changed, 'changed'))[1], 'which are recorded');
$warning = warnings_of(sub { $class->activate_storage('changed', $changed, {}) });
is_deeply([$warning, count_lines($umount_log)], ['', 1], 'after that, there is nothing to report');

# the record is written before the lock of the mount point is released: a
# process that waits for the lock finds the new mount with its new record
{
    $changed->{lfsoptions} = 'big_writes';
    my $lock = "$tmp/lock/pve-leilfs-" . Digest::SHA::sha1_hex("$tmp/mnt/changed") . ".lock";
    my $expected = ($mount_arguments->($changed, 'changed'))[1];
    my $mounts_before = count_lines($mount_log);
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        # Take the lock again and again. The first time that leil-mount has
        # run for the remount, the record must be the new one already.
        for (1 .. 200) {
            my $seen;
            PVE::Tools::lock_file($lock, 10, sub {
                $seen = (read_lines("$tmp/state/changed"))[1] // '' if count_lines($mount_log) > $mounts_before;
            });
            POSIX::_exit($seen eq $expected ? 0 : 1) if defined($seen);
            select(undef, undef, undef, 0.05);
        }
        POSIX::_exit(2);
    }
    $remount->();
    waitpid($pid, 0);
    is($? >> 8, 0, 'remount records the new settings while it still holds the lock');
}

# in use: the mount stays as it is
unlink($mount_log, $umount_log);
write_file("$tmp/umount-fails", '');
$changed->{lfsoptions} = 'ro';
ok(!eval { $remount->(); 1 }, 'remount of a storage in use fails');
is($@, "storage 'changed' is in use on node '$node' and stays mounted as it is (umount failed: umount: $tmp/mnt/changed: target is busy.). Move or stop the guests that use it and try again.\n",
    'with the reason and what to do');
ok(!-e $mount_log && $class->status('changed', $changed, {}), 'it is still mounted, and nothing was mounted over it');
ok(!grep({ m/^-l / } read_lines($umount_log)), 'and it was not detached with umount -l');
unlink("$tmp/umount-fails");

# everything that can be checked is checked before the mount is touched
unlink($mount_log, $umount_log);
ok(!eval { $remount->({ $changed->%*, lfsoptions => 'nonempty' }); 1 }, 'remount with settings that are not valid');
like($@, qr/^not touching the mount of storage 'changed': lfsoptions 'nonempty' is not valid: /, 'is refused');
$master_answers = 0;
ok(!eval { $remount->(); 1 }, 'remount while the master does not answer');
is($@, "not touching the mount of storage 'changed': the master leil-master.example.com does not answer on port 9500 from node '$node'\n",
    'is refused');
$master_answers = 1;
write_file("$tmp/priv/storage/changed.pw", "sfspassword=x\nnonempty\n", 0600);
ok(!eval { $remount->(); 1 }, 'remount with a password file that was tampered with');
like($@, qr/^not touching the mount of storage 'changed': the password file /, 'is refused');
unlink("$tmp/priv/storage/changed.pw");
unlink("$tmp/usr-bin/leil-mount");
ok(!eval { $remount->(); 1 }, 'remount without leil-mount');
like($@, qr/^not touching the mount of storage 'changed': leil-mount is not installed /, 'is refused');
install_leil_mount('usr-bin');
$storage_cfg = $changed_cfg->() . "\nleilfs: twin\n\tpath $tmp/mnt/changed\n";
ok(!eval { $remount->(); 1 }, 'remount of a mount point that another storage uses too');
is($@, "not touching the mount of storage 'changed': storage 'twin' uses the mount point '$tmp/mnt/changed' too\n", 'is refused');
$storage_cfg = $changed_cfg->();
ok(!eval { $remount->({ $changed->%*, disable => 1 }); 1 }, 'remount of a disabled storage is refused');
ok(!eval { $remount->({ $changed->%*, nodes => { 'another-node' => 1 } }); 1 }, 'so is one of a storage for other nodes');
is($@, "storage 'changed' is not for node '$node'\n", '... with the reason');
ok(!-e $umount_log && !-e $mount_log, 'none of these touched the mount');

# the new settings do not work: say that the storage is not mounted now
write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\n${help}echo 'access denied' >&2\nexit 1\n", 0755);
ok(!eval { $remount->(); 1 }, 'remount with settings that leil-mount does not accept');
is($@, "unable to mount storage 'changed' on '$tmp/mnt/changed': leil-mount failed: access denied\nStorage 'changed' is NOT mounted on node '$node' now. Correct its settings: the node then mounts it by itself.\n",
    'says why, and that the storage is not mounted now');
ok(!$class->status('changed', $changed, {}), 'which is the case');
install_leil_mount('usr-bin');
unlink($mount_log, $umount_log);
is(eval { $remount->() }, 0, 'remount of a storage that is not mounted mounts it') or diag($@);
is_deeply([count_lines($mount_log), count_lines($umount_log)], [1, 0], 'without an unmount');

# the password is part of the settings
$class->on_update_hook('changed', {}, password => 'Secret.1');
isnt(($mount_arguments->($changed, 'changed'))[1], (read_lines("$tmp/state/changed"))[1],
    'a new password is a changed setting');
unlink($mount_log);
$remount->();
like((read_lines($mount_log))[-1] // '', qr/ -c \S+\/changed\.pw /, 'and remount mounts with it');
$class->on_update_hook('changed', {}, password => undef);
$remount->();

# settings that are not accepted do not unmount anything
unlink($mount_log, $umount_log);
$warning = warnings_of(sub { $class->activate_storage('changed', { $changed->%*, lfsoptions => 'nonempty' }, {}) });
like($warning, qr/the mount option 'nonempty' is not allowed .* - the storage stays mounted, but this node cannot mount it again/,
    'settings that are not accepted are reported');
ok(!-e $umount_log, '... and the mount stays');

# a mount of an earlier version has no limit for its read cache: the record of
# version 0.2 has the mount point only, the one of 0.3 a checksum without a limit
for my $version ('0.2', '0.3', 'unknown') {
    my $id = 'old' . ($version =~ tr/.//dr);
    my $old = settings_of($id, lfsoptions => 'big_writes');
    $class->activate_storage($id, $old, {});
    my $checksum = Digest::SHA::sha1_hex(join("\0", ($mount_arguments->($old, $id))[0]->@*, ''));
    unlink("$tmp/state/$id", $mount_log, $umount_log);
    write_file("$tmp/state/$id", "$old->{path}\n") if $version eq '0.2';
    write_file("$tmp/state/$id", "$old->{path}\n$checksum\n\n") if $version eq '0.3';

    my $no_limit = qr/^warn: it was mounted without the limit for its read cache, by an earlier version of this plugin or by hand\. It can take most of the memory of this node until it is mounted again: 'pve-leilfs remount $id', when no guest on this node uses it$/m;
    like(join("\n", $report->($id, $old)->@*), $no_limit, "mount of version $version: the report says that the limit is missing");

    # another process holds the lock: it can be mounting the storage right now
    if ($version ne '0.3') {
        open(my $lock, '>>', "$tmp/lock/pve-leilfs-" . Digest::SHA::sha1_hex($old->{path}) . '.lock') or die $!;
        flock($lock, Fcntl::LOCK_EX()) or die $!;
        $warning = warnings_of(sub { $class->activate_storage($id, $old, {}) });
        my $recorded = (read_lines("$tmp/state/$id"))[1];
        is_deeply([$warning, $recorded], ['', undef], '... nothing is said or recorded while another process mounts');
        close($lock);
    }

    $warning = warnings_of(sub { $class->activate_storage($id, $old, {}) for 1 .. 3 });
    is($warning, "storage '$id': it was mounted on node '$node' without the limit for its read cache, by an earlier version of this plugin or by hand. It can take most of the memory of the node until the storage is mounted again: run 'pve-leilfs remount $id' on this node when no guest on it uses the storage, or reboot the node\n",
        '... the log says it, too, once');
    ok(!-e $umount_log && !-e $mount_log, '... and the mount is left alone');
    my $lines = join("\n", $report->($id, $old)->@*);
    like($lines, $no_limit, '... the report still says it after that');
    unlike($lines, qr/with the current settings/, '... and not that all is well');

    $class->remount($id, $old);
    $lines = join("\n", $report->($id, $old)->@*);
    like($lines, qr/^ok: it is mounted with the current settings$/m, '... until the storage is mounted again');
    unlike($lines, qr/without the limit/, '... which ends the warning');
    $class->deactivate_storage($id, $old, {});
}
# with a limit among its own options, nothing is missing
my $own_limit = { $changed->%*, lfsoptions => 'readcachemaxsizepercentage=5' };
$class->remount('changed', $own_limit);
my $checksum_own = Digest::SHA::sha1_hex(join("\0", ($mount_arguments->($own_limit, 'changed'))[0]->@*, ''));
for my $record ("$tmp/mnt/changed\n", "$tmp/mnt/changed\n$checksum_own\n\n") {
    write_file("$tmp/state/changed", $record);
    $warning = warnings_of(sub { $class->activate_storage('changed', $own_limit, {}) for 1 .. 2 });
    is($warning, '', 'an earlier mount with a limit of its own is not reported');
}
# other settings that changed are still what the message says
write_file("$tmp/state/changed", "$tmp/mnt/changed\n" . ('0' x 40) . "\n\n");
like(join("\n", $report->('changed', $changed)->@*), qr/^warn: it is mounted with earlier settings/m, 'a mount with other settings is reported as such');
$class->deactivate_storage('changed', $changed, {});
$storage_cfg = '';

# Folders for the content in a mount point where nothing is mounted: a process that
# found the storage mounted makes them there if it is unmounted at that moment.
# leil-mount does not mount over them.
{
    my $strict = $fake_leil_mount =~ s{^(#!\S+\n)}{$1for path in "\$@"; do :; done; [ "\$1" = --help ] || [ -z "\$(ls -A "\$path")" ] || { echo "mountpoint \$path is not empty" >&2; exit 1; }\n}r;
    write_file("$tmp/usr-bin/leil-mount", $strict, 0755);
    my $scfg = settings_of('left', content => { images => 1, iso => 1, vztmpl => 1, backup => 1 }, 'content-dirs' => { backup => 'my/backups' });
    my $dir = "$tmp/mnt/left";
    make_path(map { "$dir/$_" } qw(images template/iso template/cache my/backups));
    ok(eval { $class->activate_storage('left', $scfg, {}); 1 }, 'empty folders for the content do not stop a mount') or diag($@);
    $class->deactivate_storage('left', $scfg, {});
    File::Path::remove_tree($dir);

    make_path("$dir/images/100", "$dir/template/iso", "$dir/other", "$dir/dump");
    write_file("$dir/images/100/vm-100-disk-0.raw", 'data');
    ok(!eval { $class->activate_storage('left', $scfg, {}); 1 }, 'a folder with something in it does');
    like($@, qr/is not empty/, '... with the message of leil-mount');
    is_deeply([read_lines("$dir/images/100/vm-100-disk-0.raw")], ['data'], '... and nothing in it is touched');
    ok(-d "$dir/other" && -d "$dir/dump", '... nor a folder that is not one of this storage');
    File::Path::remove_tree($dir);
    install_leil_mount('usr-bin');
}

# A mount whose process is gone

my $dead = settings_of('dead');
$class->activate_storage('dead', $dead, {});
my $dead_dir = "$tmp/mnt/dead";
my $break_mount = sub {
    # the directory does not answer: for the base plugin, that is a directory that is not there
    File::Path::remove_tree($dead_dir);
};
my @probed;

# the master is away: no answer, or another error
for my $answer (undef, 0, POSIX::EIO()) {
    $break_mount->();
    unlink($mount_log, $umount_log);
    local $probe_result = sub { push @probed, $_[0]; return $answer };
    ok(!eval { $class->activate_storage('dead', $dead, {}); 1 }, 'a mount that does not answer is not active');
    my $reason = defined($answer) ? "directory '$dead_dir' does not exist or is unreachable"
        : "the mount on '$dead_dir' does not answer"; # Proxmox VE is not asked: that could block
    is($@, "unable to activate storage 'dead' - $reason\n", '... with the reason');
    ok(!-e $umount_log && !-e $mount_log, '... and is left alone: ' . (defined($answer) ? "error $answer" : 'no answer'));
}
ok(scalar(@probed), 'the mount was asked');

# its process is gone
{
    my $answers = 0;
    local $probe_result = sub { $answers++; return POSIX::ENOTCONN() };
    $warning = warnings_of(sub {
        ok(eval { $class->activate_storage('dead', $dead, {}); 1 }, 'a mount whose process is gone is replaced') or diag($@);
    });
    ok($answers >= 2, 'after asking twice');
}
like($warning, qr/^storage 'dead': the process of the mount on '\Q$dead_dir\E' was gone \("Transport endpoint is not connected"\), mounting the storage again\. Guests on node '\Q$node\E' that had disks on it have to be stopped and started\.$/,
    'it says so, and what to do about the guests');
is_deeply([read_lines($umount_log)], [$dead_dir], 'the dead mount is unmounted');
is(scalar(read_lines($mount_log)), 1, 'and the storage mounted again');
ok(-d "$dead_dir/images" && $class->status('dead', $dead, {}), 'it is active');

# guests still have its files open: only then umount -l
$break_mount->();
unlink($mount_log, $umount_log);
write_file("$tmp/umount-fails", '');
{
    local $probe_result = sub { return POSIX::ENOTCONN() };
    $warning = warnings_of(sub {
        ok(!eval { $class->activate_storage('dead', $dead, {}); 1 }, 'the next dead mount within the retry interval is not replaced');
    });
    ok(!-e $umount_log, '... nothing is unmounted');

    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::RETRY_INTERVAL = 0;
    $warning = warnings_of(sub {
        ok(eval { $class->activate_storage('dead', $dead, {}); 1 }, 'after the interval it is') or diag($@);
    });
}
is_deeply([read_lines($umount_log)], [$dead_dir, "-l $dead_dir"], 'a dead mount that is busy is detached with umount -l');
is(scalar(read_lines($mount_log)), 1, 'and the storage mounted again');
unlink("$tmp/umount-fails");

# one odd answer is not enough
$break_mount->();
unlink($mount_log, $umount_log);
{
    my $answers = 0;
    local $probe_result = sub { return $answers++ ? 0 : POSIX::ENOTCONN() };
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::RETRY_INTERVAL = 0;
    ok(!eval { $class->activate_storage('dead', $dead, {}); 1 }, 'a mount that answers the second time is not dead');
    ok(!-e $umount_log, '... and is left alone');
}
make_path($dead_dir);
$class->deactivate_storage('dead', $dead, {});

# Snapshots and clones of raw images

my $snap = settings_of('snap', lfssnapshots => 1);
my $nosnap = settings_of('snap');
my $snap_dir = "$tmp/mnt/snap/images";
$class->activate_storage('snap', $snap, {});
leil_calls();
make_path("$snap_dir/100", "$snap_dir/900");
write_file("$snap_dir/100/vm-100-disk-0.raw", "first\n");
write_file("$snap_dir/100/vm-100-disk-1.qcow2", "not really qcow2\n");
write_file("$snap_dir/900/base-900-disk-0.raw", "template\n", 0444);
my ($raw, $qcow2, $base_image) = ('100/vm-100-disk-0.raw', '100/vm-100-disk-1.qcow2', '900/base-900-disk-0.raw');

my $feature = sub {
    my ($scfg, $name, $volname, $snapname, $opts) = @_;
    return $class->volume_has_feature($scfg, $name, 'snap', $volname, $snapname, 0, $opts) ? 1 : 0;
};
is($feature->($nosnap, 'snapshot', $raw), 0, 'without lfssnapshots, a raw image cannot have snapshots');
is($feature->($snap, 'snapshot', $raw), 1, 'with it, it can');
is($feature->($snap, 'snapshot', $base_image), 0, '... a base image cannot');
is($feature->($_, 'snapshot', $qcow2), 1, 'a qcow2 image can either way') for $snap, $nosnap;
is($feature->($nosnap, 'copy', $raw, 'one'), 0, 'without it, no copy from a snapshot of a raw image');
is($feature->($snap, 'copy', $raw, 'one'), 1, 'with it, a copy from a snapshot');
is($feature->($_, 'copy', $raw), 1, 'a copy of the image either way') for $snap, $nosnap;
is($feature->($_, 'clone', $base_image), 1, 'a linked clone of a raw base image either way') for $snap, $nosnap;
is($feature->($nosnap, 'clone', $base_image, undef, { valid_target_formats => ['raw', 'subvol'] }), 0,
    'without it, not for a guest that needs a raw image (container)');
is($feature->($snap, 'clone', $base_image, undef, { valid_target_formats => ['raw', 'subvol'] }), 1, 'with it, also for that');
is($feature->($snap, 'clone', $base_image, undef, { valid_target_formats => ['qcow2'] }), 0, '... but not where only qcow2 will do');
is($feature->($snap, 'clone', $raw), 0, 'no linked clone of an image that is not a base image');
is($feature->($snap, 'clone', $base_image, 'one'), 0, 'none from a snapshot');
is($feature->($_, 'template', $raw), 1, 'other features are those of Proxmox VE') for $snap, $nosnap;
is($class->volume_snapshot_needs_fsfreeze(), 1, 'containers get frozen for a snapshot');

ok(!eval { $class->volume_snapshot($nosnap, 'snap', $raw, 'one'); 1 }, 'no snapshot without lfssnapshots');
is($@, "storage 'snap' has snapshots of raw images switched off (setting 'lfssnapshots')\n", 'with the reason');
is_deeply(leil_calls(), [], '... and without running the tool');

ok(eval { $class->volume_snapshot($snap, 'snap', $raw, 'one'); 1 }, 'a snapshot of a raw image') or diag($@);
my $tool_copies = sub { return [map { s/\.copy-[0-9]+-[0-9]+$/.copy-X/r } leil_calls()->@*] };
is_deeply($tool_copies->(), ["repquota -n -a $tmp/mnt/snap", "makesnapshot $snap_dir/$raw $snap_dir/$raw.snap-one.copy-X"],
    'is made with leil makesnapshot, next to the image, after a look at the quota');
is_deeply([sort map { s/^.*\///r } glob("$snap_dir/100/*")], ['vm-100-disk-0.raw', 'vm-100-disk-0.raw.snap-one', 'vm-100-disk-1.qcow2'],
    '... under a name of its own first, of which nothing is left');
is((stat("$snap_dir/$raw.snap-one"))[3], 1, 'the snapshot has one name only');
is_deeply([read_lines("$snap_dir/$raw.snap-one")], ['first'], 'it has the contents of the image');
is($class->filesystem_path($snap, $raw, 'one'), "$snap_dir/$raw.snap-one", 'filesystem_path() of the snapshot is that file');
is($class->filesystem_path($snap, $raw), "$snap_dir/$raw", 'filesystem_path() of the image is unchanged');
is(scalar($class->path($snap, $raw, 'snap', 'one')), "$snap_dir/$raw.snap-one", 'path() agrees');
ok(eval { $class->activate_volume('snap', $snap, $raw, 'one', {}); 1 }, 'the snapshot can be activated') or diag($@);
ok(!eval { $class->activate_volume('snap', $snap, $raw, 'none', {}); 1 }, 'one that does not exist cannot');
ok(!eval { $class->filesystem_path($snap, $qcow2 =~ s/qcow2$/vmdk/r, 'one'); 1 }, 'a vmdk image has no snapshots, as before');
is($class->filesystem_path($snap, $qcow2, 'one'), "$snap_dir/$qcow2", 'a snapshot of a qcow2 image is inside the image, as before');

ok(!eval { $class->volume_snapshot($snap, 'snap', $raw, 'one'); 1 }, 'a second snapshot with the same name');
is($@, "snapshot 'one' of 'snap:$raw' exists already\n", 'is refused');
for my $name ('', 'x', '1abc', 'a/b', '../../etc', 'a b', '-o', 'a.b', 'a' x 41, "ab\n") {
    ok(!eval { $class->volume_snapshot($snap, 'snap', $raw, $name); 1 }, 'a snapshot name that is not valid is refused');
    like($@, qr/^snapshot name '.*' is not valid$/s, '... as such');
    ok(!eval { $class->filesystem_path($snap, $raw, $name); 1 }, '... also for a path');
}
is_deeply(leil_calls(), [], '... before the tool is run');

write_file("$snap_dir/$raw", "second\n");
$class->volume_snapshot($snap, 'snap', $raw, 'two');
write_file("$snap_dir/$raw", "third\n");
leil_calls();

ok($class->volume_rollback_is_possible($snap, 'snap', $raw, 'one', []), 'rollback to an older snapshot is possible');
ok(!eval { $class->volume_rollback_is_possible($snap, 'snap', $raw, 'none', []); 1 }, 'not to one that does not exist');
is($@, "can't rollback, snapshot 'none' does not exist on 'snap:$raw'\n", '... which is said');
ok(eval { $class->volume_snapshot_rollback($snap, 'snap', $raw, 'one'); 1 }, 'rollback') or diag($@);
is_deeply($tool_copies->(), ["makesnapshot $snap_dir/$raw.snap-one $snap_dir/$raw.copy-X"], 'copies the snapshot, not over the image, which this node would not see at once');
is_deeply([read_lines("$snap_dir/$raw")], ['first'], 'the image has the contents of the snapshot');
is_deeply([read_lines("$snap_dir/$raw.snap-two")], ['second'], 'the later snapshot is still there');
ok(eval { $class->volume_snapshot_rollback($nosnap, 'snap', $raw, 'two'); 1 }, 'rollback also works with lfssnapshots switched off');
is_deeply([read_lines("$snap_dir/$raw")], ['second'], '... so that snapshots that exist stay usable');
ok(!eval { $class->volume_snapshot_rollback($snap, 'snap', $raw, 'none'); 1 }, 'rollback to a snapshot that does not exist fails');
leil_calls();

# copies that were not put in place
write_file("$snap_dir/$raw$_", "unfinished\n") for '.copy-12-345', '.snap-two.copy-1-2', '.copy-x', '0.copy-1-2';
write_file("$tmp/leil-refuses", '');
ok(!eval { $class->volume_snapshot_rollback($snap, 'snap', $raw, 'one'); 1 }, 'a rollback that LeilFS refuses fails');
is($@, "leil makesnapshot failed: exit code 255 - File exists\n", '... with the reason, which the tool prints among its other output');
is_deeply([read_lines("$snap_dir/$raw")], ['second'], '... and leaves the image as it is');
unlink("$tmp/leil-refuses");
is_deeply([sort map { s/^.*disk-0\.raw//r } glob("$snap_dir/$raw?*")], [qw(.copy-x .snap-one .snap-two 0.copy-1-2)],
    'copies that an earlier rollback or snapshot did not finish are removed, other files are not');
unlink("$snap_dir/$raw.copy-x", "$snap_dir/${raw}0.copy-1-2");
{
    # the image cannot be replaced: a directory has its name
    my $dir_image = '100/vm-100-disk-7.raw';
    make_path("$snap_dir/$dir_image");
    write_file("$snap_dir/$dir_image.snap-one", "x\n");
    ok(!eval { $class->volume_snapshot_rollback($snap, 'snap', $dir_image, 'one'); 1 }, 'an image that cannot be replaced is an error');
    like($@, qr/^unable to replace '\Q$snap_dir\E\/\Q$dir_image\E' - .+$/, '... with the reason');
    is_deeply([glob("$snap_dir/$dir_image.copy*")], [], '... and the copy is removed');
    rmdir("$snap_dir/$dir_image");
    unlink("$snap_dir/$dir_image.snap-one");
}
leil_calls();

SKIP: {
    skip 'no qemu-img', 2 if !-x '/usr/bin/qemu-img';
    my ($listed, $free_name);
    warnings_of(sub { # about the qcow2 image, which is not one
        $listed = $class->list_images('snap', $snap, 100);
        $free_name = $class->find_free_diskname('snap', $snap, 100, 'raw', 1);
    });
    is_deeply([sort map { $_->{volid} } @$listed], ["snap:$raw", "snap:$qcow2"], 'the snapshots are not listed as images');
    is($free_name, 'vm-100-disk-1.raw', 'and do not take names of disks');
}

# a volume with snapshots is not renamed or made a base image
ok(!eval { $class->rename_volume($snap, 'snap', $raw, 200); 1 }, 'an image with snapshots is not given to another guest');
is($@, "unable to rename 'snap:$raw': it has snapshots (one, two)\n", 'with the reason');
ok(!eval { $class->create_base('snap', $snap, $raw); 1 }, 'nor made a base image');
is($@, "unable to make a base image of 'snap:$raw': it has snapshots (one, two)\n", 'with the reason');
ok(-e "$snap_dir/$raw", 'the image is where it was');

ok(eval { $class->volume_snapshot_delete($snap, 'snap', $raw, 'one', 0); 1 }, 'removal of a snapshot') or diag($@);
ok(!-e "$snap_dir/$raw.snap-one" && -e "$snap_dir/$raw.snap-two", 'removes its file only');
ok(eval { $class->volume_snapshot_delete($snap, 'snap', $raw, 'one', 1); 1 }, 'removing it again is not an error');
ok(eval { $class->volume_snapshot_delete($nosnap, 'snap', $raw, 'two', 1); 1 }, 'removal also works with lfssnapshots switched off');
ok(!-e "$snap_dir/$raw.snap-two", '... and for a guest that runs');
is_deeply(leil_calls(), [], 'removal does not need the tool');

# removing the image removes its snapshots
$class->volume_snapshot($snap, 'snap', $raw, $_) for qw(one two);
write_file("$snap_dir/100/vm-100-disk-0.raw.snap-x", "not a snapshot: the name is too short\n");
write_file("$snap_dir/100/vm-100-disk-00.raw.snap-one", "of another image\n");
ok(eval { $class->free_image('snap', $nosnap, $raw, 0, 'raw'); 1 }, 'removal of an image with snapshots') or diag($@);
is_deeply(
    [sort map { s/^.*\///r } glob("$snap_dir/100/*")],
    [qw(vm-100-disk-0.raw.snap-x vm-100-disk-00.raw.snap-one vm-100-disk-1.qcow2)],
    'removes the image and its snapshots, and nothing else',
);
unlink(glob("$snap_dir/100/*"));
write_file("$snap_dir/100/vm-100-disk-0.raw", "first\n");
$class->volume_snapshot($snap, 'snap', $raw, 'one');
$class->free_image('snap', $snap, $raw, 0, 'raw');
ok(!-e "$snap_dir/100", 'the directory of a guest without images is removed, as Proxmox VE does');
leil_calls();

# linked clones
my $clone = eval { $class->clone_image($snap, 'snap', $base_image, 101) };
is($clone, '101/vm-101-disk-0.raw', 'the linked clone of a raw base image is a raw image that does not name the base image') or diag($@);
is_deeply($tool_copies->(), ["repquota -n -a $tmp/mnt/snap", "makesnapshot $snap_dir/$base_image $snap_dir/101/vm-101-disk-0.raw.copy-X"],
    'made with leil makesnapshot, after a look at the quota');
is_deeply([read_lines("$snap_dir/101/vm-101-disk-0.raw")], ['template'], 'with the contents of the base image');
is((stat("$snap_dir/101/vm-101-disk-0.raw"))[2] & 0222, 0200, 'and writable, other than the base image');
is(eval { $class->clone_image($snap, 'snap', $base_image, 101) }, '101/vm-101-disk-1.raw', 'a second clone gets the next name');
ok(!eval { $class->clone_image($snap, 'snap', $base_image, 101, 'one'); 1 }, 'no clone from a snapshot');
ok(!eval { $class->clone_image($snap, 'snap', '101/vm-101-disk-0.raw', 102); 1 }, 'none of an image that is not a base image');
like($@, qr/^clone_image only works on base images$/, '... as Proxmox VE says it');
ok(!eval { $class->clone_image($snap, 'snap', $base_image, '../1'); 1 }, 'none for something that is not the ID of a guest');
ok(eval { $class->free_image('snap', $snap, $base_image, 1, 'raw'); 1 }, 'the base image can be removed') or diag($@);
is_deeply([read_lines("$snap_dir/101/vm-101-disk-0.raw")], ['template'], '... and the clone stays');
leil_calls();

{
    # the listing of the directory is older than two of the images in it
    no warnings qw(once redefine);
    local *PVE::Storage::Custom::LeilFSPlugin::list_images = sub { return [{ volid => 'snap:101/vm-101-disk-3.raw' }] };
    write_file("$snap_dir/101/vm-101-disk-$_.raw", '') for 0, 1;
    symlink('/nowhere', "$snap_dir/101/vm-101-disk-2.raw");
    is($class->find_free_diskname('snap', $snap, 101, 'raw', 1), 'vm-101-disk-4.raw', 'a name that is taken is not given out, also if a listing does not have it');
    is($class->find_free_diskname('snap', $snap, 102, 'raw', 1), 'vm-102-disk-0.raw', 'a guest without a directory gets the first name');
    unlink("$snap_dir/101/vm-101-disk-2.raw");
}

SKIP: {
    skip 'no qemu-img', 2 if !-x '/usr/bin/qemu-img';
    make_path("$snap_dir/900");
    PVE::Tools::run_command(['/usr/bin/qemu-img', 'create', '-q', '-f', 'raw', "$snap_dir/900/base-900-disk-0.raw", '1M']);
    open(my $stdout, '>&', \*STDOUT) or die $!;
    open(STDOUT, '>', '/dev/null') or die $!; # qemu-img says what it formats
    warnings_of(sub { $clone = eval { $class->clone_image($nosnap, 'snap', $base_image, 103) } });
    open(STDOUT, '>&', $stdout) or die $!;
    is($clone, '900/base-900-disk-0.raw/103/vm-103-disk-0.qcow2', 'without lfssnapshots, the clone is the qcow2 image of Proxmox VE') or diag($@);
    is_deeply(leil_calls(), [], '... made without the tool');
}

# the quota of the folder: LeilFS counts a copy with its full size, and refuses
# all writes to a folder that is over its quota
{
    make_path("$snap_dir/100", "$snap_dir/901");
    write_file("$snap_dir/100/vm-100-disk-0.raw", "first\n");
    write_file("$snap_dir/901/base-901-disk-0.raw", "template\n", 0444);
    my $base = '901/base-901-disk-0.raw';
    my ($copy, $mib) = (67113984, 1024 * 1024); # what the stand-in prints as size
    my $hard = 1024 * $mib;
    my $quota_of = sub { write_file("$tmp/quota-output", "Directory $tmp/mnt/snap/ -- $_[0] 0 $_[1] 9 0 0\n") };
    my $files = sub { return [map { s/^.*\///r } glob("$snap_dir/100/* $snap_dir/104/*")] };

    $quota_of->($hard - $copy, $hard);
    $warning = warnings_of(sub { ok(eval { $class->volume_snapshot($snap, 'snap', $raw, 'fits'); 1 }, 'a snapshot that just fits into the quota') or diag($@) });
    is($warning, '', '... without a warning');
    is((leil_calls()->@*)[1], "dirinfo $snap_dir/$raw", '... the size is the one that LeilFS counts, not the length of the file');
    $class->volume_snapshot_delete($snap, 'snap', $raw, 'fits');

    $quota_of->($hard - $copy + 1, $hard);
    ok(!eval { $class->volume_snapshot($snap, 'snap', $raw, 'one'); 1 }, 'one byte less room, and the snapshot is refused');
    is($@, "storage 'snap': the quota of the folder has no room for a copy of 'vm-100-disk-0.raw'. 960 MiB of 1024 MiB are used,"
        . " and LeilFS counts the copy with 64 MiB. Above the quota, guests on this storage would get write errors."
        . " Remove snapshots or disks, or raise the quota.\n", '... with the numbers and what to do');
    ok(!eval { $class->clone_image($snap, 'snap', $base, 104); 1 }, 'so is a linked clone');
    like($@, qr/^storage 'snap': the quota of the folder has no room for a copy of 'base-901-disk-0\.raw'\./, '... for the same reason');
    ok(!-e "$snap_dir/104", '... and it leaves no directory behind');
    is_deeply($files->(), ['vm-100-disk-0.raw'], 'nothing was copied');
    is(scalar(grep { m/^makesnapshot/ } leil_calls()->@*), 0, '... or tried');

    local $PVE::Storage::Custom::LeilFSPlugin::QUOTA_CACHE_TIME = 3600;
    my $with_size = { $snap->%*, lfsquota => 1 };
    $class->status('snap', $with_size, {});
    $quota_of->(0, $hard);
    ok(eval { $class->volume_snapshot($with_size, 'snap', $raw, 'one'); 1 }, 'the check asks LeilFS, not the memory of the status') or diag($@);
    $quota_of->($hard, $hard);
    ok(eval { $class->volume_snapshot_rollback($snap, 'snap', $raw, 'one'); 1 }, 'a rollback works in a full folder') or diag($@);
    ok(eval { $class->volume_snapshot_delete($snap, 'snap', $raw, 'one'); 1 }, '... and so does removing a snapshot') or diag($@);

    write_file("$tmp/quota-output", "Directory $tmp/mnt/snap/ -- 1 0 0 9 0 0\nDirectory $tmp/mnt/snap/images -- 5 0 5 1 0 0\n");
    leil_calls();
    ok(eval { $class->volume_snapshot($snap, 'snap', $raw, 'one'); 1 }, 'no hard quota of the folder, no limit') or diag($@);
    is(scalar(grep { m/^dirinfo/ } leil_calls()->@*), 0, '... and no need to know the size');
    $class->volume_snapshot_delete($snap, 'snap', $raw, 'one');

    $quota_of->($hard, $hard);
    write_file("$tmp/dirinfo-output", "something else\n");
    $warning = warnings_of(sub { ok(eval { $class->volume_snapshot($snap, 'snap', $raw, 'one'); 1 }, 'a check that is not possible does not stop the snapshot') or diag($@) });
    is($warning, "storage 'snap': making a copy of '$snap_dir/$raw' without checking the quota of the folder - the output of 'leil dirinfo' was not understood\n",
        '... but is reported');
    $class->volume_snapshot_delete($snap, 'snap', $raw, 'one');
    unlink("$tmp/dirinfo-output", "$tmp/quota-output", "$snap_dir/901/base-901-disk-0.raw");
    leil_calls();
}

# the tool fails
write_file("$tmp/leil-fails", '');
make_path("$snap_dir/100");
write_file("$snap_dir/100/vm-100-disk-0.raw", "first\n");
ok(!eval { $class->volume_snapshot($snap, 'snap', $raw, 'one'); 1 }, 'a snapshot that the tool cannot make fails');
is($@, "leil makesnapshot failed: leil: permission denied\n", 'with the message of the tool');
unlink("$tmp/leil-fails");
unlink("$tmp/usr-bin/leil");
ok(!eval { $class->volume_snapshot($snap, 'snap', $raw, 'one'); 1 }, 'so does one without the tool');
like($@, qr/^the LeilFS tool 'leil' is not installed on node '\Q$node\E' .* It is needed for snapshots of raw images \(lfssnapshots\)\.$/,
    'with the reason');
install_leil('usr-bin');
leil_calls();

# The report of pve-leilfs status

my $diag = settings_of('diag', lfsgoal => '2', lfsquota => 1);
unlink("$tmp/quota-output");
is_deeply(
    $report->('diag', $diag),
    [
        'ok: the settings are valid',
        "ok: mount program: $tmp/usr-bin/leil-mount",
        "ok: tool: $tmp/usr-bin/leil",
        'info: no password is set',
        'ok: the master leil-master.example.com answers on port 9421',
        "fail: not mounted on $tmp/mnt/diag",
    ],
    'report for a storage that is not mounted',
);
ok(!-e "$tmp/mnt/diag" && !-e "$tmp/state/diag", 'the report mounts nothing');

$class->on_update_hook('diag', {}, password => 'Secret.1');
$class->activate_storage('diag', $diag, {});
leil_calls();
{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::QUOTA_CACHE_TIME = 0;
    write_file("$tmp/quota-output", "Directory $tmp/mnt/diag/ -- 1024 0 4096 12 0 0\n");
    is_deeply(
        $report->('diag', $diag),
        [
            'ok: the settings are valid',
            "ok: mount program: $tmp/usr-bin/leil-mount",
            "ok: tool: $tmp/usr-bin/leil",
            'info: a password is set',
            'ok: the master leil-master.example.com answers on port 9421',
            "ok: mounted on $tmp/mnt/diag",
            'ok: the mount answers',
            'ok: it is mounted with the current settings',
            'ok: goal and trash time are set',
            'ok: quota: 1024 of 4096 bytes used',
        ],
        'report for a storage that is fine',
    );
    unlike(join("\n", $report->('diag', $diag)->@*), qr/Secret/, 'the report does not have the password');

    $master_answers = 0;
    local $probe_result = sub { return POSIX::ENOTCONN() };
    unlink("$tmp/usr-bin/leil");
    my $broken = $report->('diag', { $diag->%*, lfsoptions => 'nonempty', lfsgoal => '3', disable => 1 });
    is_deeply(
        $broken,
        [
            'info: the storage is disabled, so it does not get mounted here',
            "fail: lfsoptions 'nonempty' is not valid: the mount option 'nonempty' is not allowed (not allowed are askpassword, debug, fsname, nonempty, sfscfgfile, sfsdebug, sfsdelayedinit, sfsmaster, sfsmeta, sfsport, sfssubfolder, subtype, in upper or lower case)",
            "ok: mount program: $tmp/usr-bin/leil-mount",
            "fail: the LeilFS tool 'leil' is not installed on node '$node' (looked for $tmp/usr-bin/leil and $tmp/usr-local-bin/leil). It is needed to set the goal of the storage (lfsgoal).",
            'info: a password is set',
            'fail: the master leil-master.example.com does not answer on port 9421',
            "ok: mounted on $tmp/mnt/diag",
            'fail: the process of the mount is gone ("Transport endpoint is not connected")',
            'info: goal, trash time and quota cannot be checked',
        ],
        'report for a storage with everything wrong',
    ) or diag(explain($broken));
    install_leil('usr-bin');
    $master_answers = 1;

    my $no_option = qr/^warn: it does not know the option 'readcachemaxsizepercentage=10'\. Its read cache can take most of the memory of this node\. Install a current LeilFS client, then run 'pve-leilfs remount diag' when no guest on this node uses the storage$/m;
    unlike(join("\n", $report->('diag', $diag)->@*), qr/does not know/, 'a client that knows the limit is not reported');
    write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\necho '    -o readcachesize=N'\n", 0755);
    like(join("\n", $report->('diag', $diag)->@*), $no_option, 'an old client that does not is');
    unlike(join("\n", $report->('diag', { $diag->%*, lfsoptions => 'readcachemaxsizepercentage=5' })->@*), qr/^warn: it does not know/m,
        '... but not for a storage with a limit of its own');
    install_leil_mount('usr-bin');

    local $probe_result = sub { return undef };
    like(join("\n", $report->('diag', $diag)->@*), qr/^fail: the mount does not answer within 2 seconds$/m, 'a mount that does not answer');
    local $probe_result = sub { return 0 };
    like(join("\n", $report->('diag', { $diag->%*, lfsport => 9500 })->@*),
        qr/^warn: it is mounted with earlier settings\. The current ones take effect when it is mounted again: 'pve-leilfs remount diag', when no guest on this node uses it$/m,
        'a mount with earlier settings');
    like(join("\n", $report->('diag', { $diag->%*, nodes => { 'another-node' => 1 } })->@*),
        qr/^info: the storage is not for node '\Q$node\E', so it does not get mounted here$/m, 'a storage for other nodes');
}
is_deeply([grep { !m/^repquota / } leil_calls()->@*], [], 'the report changes nothing on the storage');
$class->on_update_hook('diag', {}, password => undef);

# the password among the mount options, of an earlier version
my $in_options = { $diag->%*, lfsoptions => 'sfspassword=Secret.1,ro' };
my ($hint) = grep { m/password/ } $report->('diag', $in_options)->@*;
is($hint, "warn: the password of the master is among its mount options, where every user of a node can read it. Move it in one step: 'pvesm set diag --password --lfsoptions <the other options>', or '--delete lfsoptions' if there are no others",
    'the report has the whole command that moves the password');
$class->on_update_hook('diag', {}, password => 'Secret.1');
my @hints = grep { m/password/ } $report->('diag', $in_options)->@*;
is_deeply(\@hints, ["fail: the storage has a password, and 'sfspassword' among its mount options, so it cannot be mounted again. Take the option out: 'pvesm set diag --lfsoptions <the other options>', or '--delete lfsoptions' if there are no others"],
    'and with a password in both places, it says that the next mount fails, and how to correct that');
$class->on_update_hook('diag', {}, password => undef);
$class->deactivate_storage('diag', $diag, {});

# with systemd: the unit of the mount
{
    no warnings 'once';
    local $PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUNTIME_DIR = $tmp;
    write_file("$bin/systemd-run", "#!/bin/sh\nwhile [ \"\$1\" != \"--\" ]; do shift; done\nshift\nexec \"\$@\"\n", 0755);
    my $unit = $class->can('scope_unit_name')->("$tmp/mnt/unit");
    my $unit_scfg = settings_of('unit');
    write_file("$bin/systemctl", "#!/bin/sh\necho inactive\n", 0755);
    $class->activate_storage('unit', $unit_scfg, {});
    write_file("$bin/systemctl", "#!/bin/sh\necho active\n", 0755);
    like(join("\n", $report->('unit', $unit_scfg)->@*), qr/^ok: its process runs in the systemd unit \Q$unit\E$/m,
        'the report names the unit of the mount');
    write_file("$bin/systemctl", "#!/bin/sh\necho inactive\n", 0755);
    like(join("\n", $report->('unit', $unit_scfg)->@*),
        qr/^warn: the systemd unit \Q$unit\E is inactive: the process of the mount is not in a unit of its own \(mounted by hand, or by version 0\.1\?\)$/m,
        '... and says if there is none');
    $class->deactivate_storage('unit', $unit_scfg, {});
}

# The command pve-leilfs, in a process of its own with this test's stand-ins

my $command_env = "$tmp/command-env.pl";
write_file($command_env, <<"EOF");
use strict;
use warnings;
no warnings qw(once redefine);
use lib '$FindBin::Bin/../src';
if (!-e '$installed_plugin') {
    require PVE::Storage::Plugin;
    require PVE::Storage::Custom::LeilFSPlugin;
    PVE::Storage::Custom::LeilFSPlugin->register();
}
require PVE::Storage;
require PVE::Network;
\@PVE::Storage::Custom::LeilFSPlugin::LEIL_MOUNT_PATHS = ('$tmp/usr-bin/leil-mount');
\@PVE::Storage::Custom::LeilFSPlugin::LEIL_TOOL_PATHS = ('$tmp/usr-bin/leil');
\$PVE::Storage::Custom::LeilFSPlugin::STATE_DIR = '$tmp/state';
\$PVE::Storage::Custom::LeilFSPlugin::LOCK_DIR = '$tmp/lock';
\$PVE::Storage::Custom::LeilFSPlugin::UMOUNT = '$bin/umount';
require PVE::Storage::Custom::LeilFSPlugin::Servers;
\$PVE::Storage::Custom::LeilFSPlugin::Servers::EUID = -e '$tmp/not-root' ? 1000 : 0;
\$PVE::Storage::Custom::LeilFSPlugin::Servers::PROC = '$tmp/no-proc';
\$PVE::Storage::Custom::LeilFSPlugin::Servers::UNIT_DIR = '$tmp/no-units';
*PVE::Cluster::check_cfs_is_mounted = sub { return !-e '$tmp/no-cfs' };
\$PVE::Storage::Custom::LeilFSPlugin::CRED_DIR = '$tmp/priv/storage';
\$PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUNTIME_DIR = '$tmp/no-systemd';
\$PVE::Storage::Custom::LeilFSPlugin::PROBE_MOUNT = sub { return 0 };
*PVE::Network::tcp_ping = sub { return \$_[0] ne 'away.example.com' };
*PVE::ProcFSTools::parse_proc_mounts = sub {
    open(my \$fh, '<', '$mounts_file') or die \$!;
    local \$/ = undef;
    return PVE::ProcFSTools::parse_mounts(<\$fh>);
};
*PVE::Storage::config = sub {
    open(my \$fh, '<', '$tmp/storage.cfg') or die \$!;
    local \$/ = undef;
    return PVE::Storage::Plugin->parse_config('storage.cfg', <\$fh>);
};
1;
EOF
{
    my $run = sub {
        my (@args) = @_;
        write_file("$tmp/storage.cfg", $storage_cfg);
        my $pid = open(my $pipe, '-|') // die "fork: $!";
        if (!$pid) {
            open(STDERR, '>&', \*STDOUT);
            exec($^X, (map { "-I$_" } @INC), '-e',
                'require shift(@ARGV); my $script = shift(@ARGV); do $script; die $@ if $@; die "$script: $!"',
                $command_env, "$FindBin::Bin/../scripts/pve-leilfs", @args)
                or POSIX::_exit(127);
        }
        local $/ = undef;
        my $output = <$pipe>;
        close($pipe);
        return ($? >> 8, $output);
    };

    my $cmd_scfg = settings_of('cmd');
    $storage_cfg = "leilfs: cmd\n\tpath $tmp/mnt/cmd\n\tlfsmaster leil-master.example.com\n\tcontent images\n\n"
        . "leilfs: away\n\tpath $tmp/mnt/away\n\tlfsmaster away.example.com\n\tdisable 1\n\n"
        . "dir: other\n\tpath /var/lib/other\n";
    $class->activate_storage('cmd', $cmd_scfg, {});

    my ($status, $output) = $run->('status', 'cmd');
    is($output, <<"EOF", 'pve-leilfs status of a storage that is fine');
cmd on node $node:
  OK    the settings are valid
  OK    mount program: $tmp/usr-bin/leil-mount
  INFO  no password is set
  OK    the master leil-master.example.com answers on port 9421
  OK    mounted on $tmp/mnt/cmd
  OK    the mount answers
  OK    it is mounted with the current settings
EOF
    is($status, 0, '... exits with 0');

    ($status, $output) = $run->('status');
    like($output, qr/^away on node \Q$node\E:\n  INFO  the storage is disabled, so it does not get mounted here\n.*^  FAIL  the master away\.example\.com does not answer on port 9421\n  INFO  not mounted on \S+\ncmd on node /ms,
        'without a name, it reports all LeilFS storages');
    unlike($output, qr/^other/m, '... and no storage of another type');
    is($status, 1, '... and exits with 1 for a failure');

    ($status, $output) = $run->('status', 'other', 'missing');
    is($output, "other:\n  FAIL  this is a storage of type 'dir', not 'leilfs'\nmissing:\n  FAIL  there is no storage with this ID\n",
        'storages of another type, or that do not exist, are named as such');
    is($status, 1, '... with exit status 1');

    ($status, $output) = $run->('status', 'a;b');
    is_deeply([$status, $output], [2, "'a;b' is not the ID of a storage\n"], 'something that is not an ID is refused');
    my $usage = "usage: pve-leilfs status [<storage> ...]\n       pve-leilfs remount <storage>\n       pve-leilfs servers [--fix]\n       pve-leilfs help\n";
    ($status, $output) = $run->('unmount', 'cmd');
    is_deeply([$status, $output], [2, $usage], 'there is no other command');
    ($status, $output) = $run->();
    is($status, 2, 'nor a default');
    ($status, $output) = $run->('help');
    is_deeply([$status, $output], [0, $usage], 'help');

    # remount
    unlink($mount_log, $umount_log);
    ($status, $output) = $run->('remount', 'cmd');
    is_deeply([$status, $output], [0, "storage 'cmd' is mounted with its current settings\n"], 'pve-leilfs remount');
    is_deeply([count_lines($umount_log), count_lines($mount_log)], [1, 1], '... unmounted and mounted once');
    write_file("$tmp/umount-fails", '');
    ($status, $output) = $run->('remount', 'cmd');
    is($status, 1, 'remount of a storage in use exits with 1');
    like($output, qr/^storage 'cmd' is in use on node '\Q$node\E' and stays mounted as it is /, '... and says why');
    unlink("$tmp/umount-fails");
    ($status, $output) = $run->('remount', 'other');
    is_deeply([$status, $output], [2, "'other' is not a storage of type 'leilfs'\n"], 'remount of a storage of another type');
    ($status, $output) = $run->('remount');
    is_deeply([$status, $output], [2, $usage], 'remount needs a storage');
    ($status, $output) = $run->('remount', 'cmd', 'away');
    is_deeply([$status, $output], [2, $usage], '... and takes one only');
    for my $args (['--fix', 'x'], ['cmd'], ['--Fix']) {
        ($status, $output) = $run->('servers', @$args);
        is_deeply([$status, $output], [2, $usage], "servers does not take '@$args'");
    }
    write_file("$tmp/not-root", '');
    for my $args (['servers'], ['servers', '--fix'], ['status'], ['remount', 'cmd']) {
        ($status, $output) = $run->(@$args);
        is_deeply([$status, $output], [2, "pve-leilfs has to be run as root\n"], "not without root: @$args");
    }
    ($status, $output) = $run->('help');
    is_deeply([$status, $output], [0, $usage], '... but the help is for everybody');
    unlink("$tmp/not-root");

    write_file("$tmp/no-cfs", '');
    ($status, $output) = $run->('status');
    is_deeply([$status, $output], [2, "the cluster file system (pmxcfs) is not mounted: no storage configuration to read\n"],
        'without the cluster file system, the command says so');
    unlink("$tmp/no-cfs");

    $storage_cfg = "dir: other\n\tpath /var/lib/other\n";
    ($status, $output) = $run->('status');
    is_deeply([$status, $output], [0, "no storage of type 'leilfs' is configured\n"], 'no LeilFS storage is not a failure');

    $class->deactivate_storage('cmd', $cmd_scfg, {});
    $storage_cfg = '';
}

# Import, and the options of the other storage types for files

($cfg, $warnings) = parse(<<"EOF");
leilfs: full
	path $tmp/mnt/full
	lfsmaster leil-master.example.com
	lfsgoal default=2,backup=ec_8_2
	lfstrashtime 86400
	lfsquota 1
	lfssnapshots 1
	content images,import,backup
	content-dirs backup=backups
	format qcow2
	preallocation metadata
	bwlimit migration=1000
	create-base-path 0
	create-subdirs 1
EOF
is_deeply($warnings, [], 'a storage with all new settings is read without warnings');
my $full = $cfg->{ids}->{full};
is_deeply(
    [$full->@{qw(lfsgoal lfstrashtime lfsquota lfssnapshots format preallocation)}],
    ['default=2,backup=ec_8_2', 86400, 1, 1, 'qcow2', 'metadata'],
    'with their values',
);
ok($full->{content}->{import}, 'import is a content type');
ok(!exists($full->{password}), 'a password is never among the settings');
is($class->get_subdir($full, 'backup'), "$tmp/mnt/full/backups", 'content-dirs is used');
is($class->can('get_import_metadata') ? 1 : 0, 1, 'import metadata is handled');
($cfg, $warnings) = parse("leilfs: loose\n\tpath $tmp/mnt/loose\n\tlfsgoal not a goal\n\tlfstrashtime soon\n");
is($cfg->{ids}->{loose}->{lfsgoal}, 'not a goal', 'a goal that is not valid is kept when the file is read');
ok(!eval { $class->activate_storage('loose', $cfg->{ids}->{loose}, {}); 1 }, '... and keeps the storage from being mounted');
like($@, qr/^unable to mount storage 'loose': lfsgoal 'not a goal' is not valid: /, 'with the reason');

done_testing();
