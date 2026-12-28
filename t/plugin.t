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
make_path($bin, "$tmp/usr-bin", "$tmp/usr-local-bin", "$tmp/state", "$tmp/lock");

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
my $fake_leil_mount = <<"EOF";
#!/bin/sh
sleep 0.3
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
    [qw(backup images iso rootdir snippets vztmpl)],
    'content types',
);
is_deeply([sort keys $pd->{format}->[0]->%*], [qw(qcow2 raw vmdk)], 'image formats');
is_deeply($pd->{'sensitive-properties'}, {}, 'no sensitive properties');

is_deeply(
    [sort keys $class->options()->%*],
    [
        sort qw(path lfsmaster lfsport lfssubfolder lfsoptions nodes shared disable content
            prune-backups max-protected-backups)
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
            'leilfssubfolder=/x', 'fsmeta', 'ro,qfscfgfile=/etc/x', 'zfsdebug', 'xfsdelayedinit',
            'sfssubfolder=/x', 'fsname=x', 'subtype=y', 'NonEmpty', 'DEBUG', 'SfsMaster=other',
            'SFSSUBFOLDER=/x', 'FsName=x', 'ro,nonempty', 'ro, Debug', '-o ro -o NONEMPTY',
            'sfsmeta ro', 'a=1 subtype=b',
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
        ok(eval { $class->on_add_hook('x', { $base->%*, $key => $value }); 1 },
            "add: $key '" . $shown->($value) . "' is valid")
            or diag($@);
    }
    for my $value ($values{$key}->{bad}->@*) {
        ok(!eval { $class->on_add_hook('x', { $base->%*, $key => $value }); 1 },
            "add: $key '" . $shown->($value) . "' is refused");
        like($@, qr/^\Q$key\E '/, '... with an error that names the setting') if $value ne '';
    }
}
# ... when it is changed, by whichever hook this version of Proxmox VE calls, ...
my @update_hooks = (sub { $class->on_update_hook('x', $_[0]) });
push @update_hooks, sub { $class->on_update_hook_full('x', { $base->%* }, $_[0], [], {}) }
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
        "$tmp/mnt/one",
    ],
    'leil-mount -H <master> -P <port> -S <subfolder> -o <option> <path>',
);
is_deeply(
    $class->can('mount_command')->({ path => '/mnt/pve/x' }),
    ["$tmp/usr-bin/leil-mount", '-P', 9421, '/mnt/pve/x'],
    'the port defaults to 9421, nothing else is passed unless set',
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
        '/mnt/pve/x',
    ],
    'settings of version 0.1: one "-o" per option, subfolder with a leading "/"',
);
for my $folder (sort keys %folders) {
    my $cmd = $class->can('mount_command')->({ path => '/mnt/pve/x', lfssubfolder => $folder });
    is_deeply($cmd, ["$tmp/usr-bin/leil-mount", '-P', 9421, '-S', $folders{$folder}, '/mnt/pve/x'],
        "-S for subfolder '$folder'");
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
            '--property=After=network-online.target',
            '--property=Before=pve-guests.service pve-ha-lrm.service',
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
    ["-H leil-master.example.com -P 9500 -S /proxmox -o big_writes -o cache=1 $tmp/mnt/one"],
    'leil-mount was run once, with the arguments of the storage',
);
ok(-d "$tmp/mnt/one/$_", "content directory $_ exists") for qw(images template/iso dump);
is_deeply([read_lines("$tmp/state/one")], ["$tmp/mnt/one"], 'the mount is recorded');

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
    ["-H leil-master.example.com -P 9421 $tmp/mnt/two"],
    '... and leil-mount ran once',
);
is(scalar(grep { m{ \Q$tmp\E/mnt/two } } read_lines($mounts_file)), 1, '... for one mount');

# leil-mount fails, or does not mount

write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\necho 'can not connect to master' >&2\nexit 1\n", 0755);
my $scfg3 = { $scfg2->%*, path => "$tmp/mnt/three" };
ok(!eval { $class->activate_storage('three', $scfg3, {}); 1 }, 'activation fails if leil-mount fails');
like($@, qr/^unable to mount storage 'three' on '\S+mnt\/three': leil-mount failed: can not connect to master$/,
    'the error has the message of leil-mount');
ok(!-e "$tmp/mnt/three/images", 'no content directory is created below an unmounted path');
ok(!-e "$tmp/state/three", 'and no mount is recorded');

# a password among the options is not repeated in messages
ok(
    !eval { $class->activate_storage('three', { $scfg3->%*, lfsoptions => 'sfspassword=Secret.1,ro' }, {}); 1 },
    'activation fails with a password among the options',
);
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
write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\nexec sleep 30\n", 0755);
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
write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\necho \"bad option: \$*\" >&2\necho 'usage: leil-mount ...' >&2\nexit 1\n", 0755);
ok(
    !eval { $class->activate_storage('three', { $scfg3->%*, lfsoptions => 'sfspassword=Secret.1,ro' }, {}); 1 },
    'activation fails if leil-mount complains about its options',
);
like($@, qr/ - bad option: .* -o sfspassword=\*\*\* -o ro /, 'the error has what leil-mount printed');
unlike($@, qr/Secret/, '... with the password masked');

write_file("$tmp/usr-bin/leil-mount", "#!/bin/sh\nexit 0\n", 0755);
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
    my $mount_line = "-H leil-master.example.com -P 9421 $path";

    unlink($mount_log);
    ok(eval { $class->activate_storage('five', $scfg5, {}); 1 }, 'activation with systemd') or diag($@);
    is_deeply([read_lines($ctl_log)], [$show], 'the state of the scope was asked for');
    is_deeply(
        [read_lines($run_log)],
        [
            "--quiet --collect --scope --unit=$unit"
                . " --description=LeilFS mount of Proxmox VE storage 'five' on $path"
                . " --property=After=network-online.target"
                . " --property=Before=pve-guests.service pve-ha-lrm.service"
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

is($class->check_connection('x', { path => '/mnt/pve/x' }), 1, 'no check without lfsmaster');
my $listener = IO::Socket::INET->new(Listen => 1, LocalAddr => '127.0.0.1', LocalPort => 0)
    or die "listen: $!";
my $port = $listener->sockport();
ok($class->check_connection('x', { lfsmaster => '127.0.0.1', lfsport => $port }),
    'a master that listens is online');
close($listener);
ok(!$class->check_connection('x', { lfsmaster => '127.0.0.1', lfsport => $port }),
    'a master that does not is offline');

done_testing();
