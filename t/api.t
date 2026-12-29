#!/usr/bin/perl

# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# Adds, changes, reads and removes LeilFS storages through the API handlers
# of Proxmox VE (PVE::API2::Storage::Config), the code behind 'pvesm' and the
# web interface: parameter checks, hooks, activation and the image functions.
#
# The storage configuration is kept in memory and nothing is mounted: the
# test replaces the functions that read and write /etc/pve/storage.cfg and
# uses stand-ins for leil-mount and umount, and it dies if anything tries to
# write the cluster configuration all the same.
#
# Needs libpve-storage-perl and libpve-access-control. Skipped without them.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../src";

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

my $class;

BEGIN {
    $class = 'PVE::Storage::Custom::LeilFSPlugin';

    my $skip = sub {
        my ($reason) = $@ =~ m/^(.*?)(?: \(you may need| at |\n)/;
        plan skip_all => "the Perl modules of Proxmox VE are not available ($reason)";
    };

    # see t/plugin.t for the order
    if (!-e '/usr/share/perl5/PVE/Storage/Custom/LeilFSPlugin.pm') {
        eval { require PVE::Storage::Plugin; require PVE::Storage::Custom::LeilFSPlugin; 1 }
            or $skip->();
        $class->register();
    }
    eval {
        require PVE::Storage;
        require PVE::API2::Storage::Config;
        require PVE::RPCEnvironment;
        1;
    } or $skip->();

    PVE::Storage::Plugin->private()->{plugindata}->{leilfs} = $class->plugindata();
}

use PVE::Cluster;
use PVE::INotify;
use PVE::ProcFSTools;

like($INC{'PVE/Storage/Custom/LeilFSPlugin.pm'}, qr{/src/PVE/}, 'testing the plugin of this tree');

my $node = PVE::INotify::nodename();
my $tmp = tempdir('leilfs-api-XXXXXX', TMPDIR => 1, CLEANUP => 1);
make_path("$tmp/bin", "$tmp/state", "$tmp/lock");

my $mounts_file = "$tmp/mounts";
my $mount_log = "$tmp/leil-mount.log";
my $umount_log = "$tmp/umount.log";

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

write_file($mounts_file, "/dev/sda1 / ext4 rw 0 0\n");
write_file("$tmp/bin/leil-mount", <<"EOF", 0755);
#!/bin/sh
echo "\$*" >> $mount_log
for path in "\$@"; do :; done
echo "leilfs#master:9421 \$path fuse rw 0 0" >> $mounts_file
EOF
write_file("$tmp/bin/umount", <<"EOF", 0755);
#!/bin/sh
echo "\$1" >> $umount_log
grep -v " \$1 fuse " $mounts_file > $mounts_file.new
mv $mounts_file.new $mounts_file
EOF

# The storage configuration of this test, as the text of storage.cfg
my $storage_cfg = '';

{
    no warnings qw(once redefine);

    @PVE::Storage::Custom::LeilFSPlugin::LEIL_MOUNT_PATHS =
        ("$tmp/nowhere/leil-mount", "$tmp/bin/leil-mount");
    $PVE::Storage::Custom::LeilFSPlugin::UMOUNT = "$tmp/bin/umount";
    $PVE::Storage::Custom::LeilFSPlugin::STATE_DIR = "$tmp/state";
    $PVE::Storage::Custom::LeilFSPlugin::LOCK_DIR = "$tmp/lock";
    $PVE::Storage::Custom::LeilFSPlugin::SYSTEMD_RUNTIME_DIR = "$tmp/no-systemd";

    *PVE::ProcFSTools::parse_proc_mounts = sub {
        open(my $fh, '<', $mounts_file) or die "$mounts_file: $!";
        local $/ = undef;
        return PVE::ProcFSTools::parse_mounts(<$fh>);
    };
    # no master to ask whether it is online
    *PVE::Storage::Custom::LeilFSPlugin::check_connection = sub { return 1 };

    *PVE::Storage::config = sub {
        return PVE::Storage::Plugin->parse_config('storage.cfg', $storage_cfg);
    };
    *PVE::Storage::write_config = sub {
        my ($cfg) = @_;
        $storage_cfg = PVE::Storage::Plugin->write_config('storage.cfg', $cfg);
        return;
    };
    *PVE::Storage::lock_storage_config = sub {
        my ($code, $errmsg) = @_;
        my $res = eval { $code->() };
        if (my $err = $@) {
            $errmsg ? die "$errmsg: $err" : die $err;
        }
        return $res;
    };

    # nothing of this test may reach the cluster
    my $forbidden = sub { die "the test must not touch the cluster configuration\n" };
    *PVE::Cluster::cfs_write_file = $forbidden;
    *PVE::Cluster::cfs_lock_file = $forbidden;
    # the lock that guards the images of a shared storage: just run the code
    *PVE::Cluster::cfs_lock_storage = sub {
        my ($storeid, $timeout, $code, @param) = @_;
        my $res = eval { $code->(@param) };
        return $res;
    };
    *PVE::Cluster::assert_min_cluster_version = sub { };
    *PVE::AccessControl::remove_storage_access = sub { };
}

my $rpcenv = PVE::RPCEnvironment->init('cli');
$rpcenv->set_user('root@pam');

my $api = 'PVE::API2::Storage::Config';

# Calls a handler the way the API server does, with the check of the
# parameters against the schema. Returns the result, the error as one line,
# and the warnings.
sub call {
    my ($name, $param) = @_;

    my $info = $api->map_method_by_name($name);
    my @warnings;
    local $SIG{__WARN__} = sub { push @warnings, @_ };

    my $res = eval { $api->handle($info, { $param->%* }) };
    my $err = $@;
    if (ref($err)) {
        my $errors = $err->{errors} // {};
        $err = join(' ', $err->{msg} // '', map { "$_: $errors->{$_}" } sort keys $errors->%*);
    }
    $err =~ s/\s+/ /g;
    $err =~ s/ $//;

    return ($res, $err, join('', @warnings));
}

sub stored {
    my ($storeid) = @_;
    return PVE::Storage::config()->{ids}->{$storeid};
}

my ($res, $err, $warnings);

# What the API refuses, before anything is stored or mounted

my $path = "$tmp/mnt/s1";
for my $bad (
    [lfsmaster => 'a;b'], [lfsmaster => '-m'], [lfsport => 70000], [lfssubfolder => '/a/../b'],
    [lfsoptions => 'x;y'], [lfsoptions => 'a=$(id)'], [lfsoptions => 'ro,,x'],
    [lfsoptions => '-o ro -x'], [lfsoptions => 'ro,NonEmpty'], [lfsoptions => 'DEBUG'],
    [lfsoptions => 'SfsMaster=other'], [lfsoptions => 'askpassword'], [lfsoptions => 'ro,SfsDelayedInit'],
    [lfsoptions => 'sfscfgfile=/etc/x'], [lfsoptions => 'xfsmaster=other'],
    [path => 'relative'], [content => 'images,nonsense'],
    [bogus => 1],
) {
    my ($key, $value) = $bad->@*;
    ($res, $err) = call('create',
        { type => 'leilfs', storage => 's1', path => $path, lfsmaster => 'master', $key => $value });
    like($err, qr/\Q$key\E/, "create refuses $key=$value, and the error names the setting");
}
($res, $err) =
    call('create', { type => 'leilfs', storage => 's1', path => '/etc/leilfs', lfsmaster => 'm' });
like($err, qr/system directory/, 'create refuses a system directory as mount point');
ok(!-e $mount_log, 'nothing was mounted');
ok(!stored('s1'), 'and nothing was stored');

# A storage, from the request to the mount

($res, $err, $warnings) = call('create', {
    type => 'leilfs',
    storage => 's1',
    path => $path,
    lfsmaster => 'leil-master.example.com',
    lfssubfolder => '/pve',
    lfsoptions => 'ro,cache=1',
    content => 'images,rootdir,iso,vztmpl,backup,snippets',
    'prune-backups' => 'keep-last=2',
    'max-protected-backups' => 3,
    nodes => $node,
});
is($err, '', 'create') or diag($warnings);
is_deeply(
    [read_lines($mount_log)],
    ["-H leil-master.example.com -P 9421 -S /pve -o ro -o cache=1 $path"],
    'the storage was mounted once, with its settings',
);
like($storage_cfg, qr/^leilfs: s1\n/m, 'the section is in the configuration');
like($storage_cfg, qr/^\tshared 1$/m, 'with "shared 1"');
like($storage_cfg, qr/^\tpath \Q$path\E$/m, 'and the mount point');

($res, $err) = call('read', { storage => 's1' });
is($err, '', 'read');
is($res->{shared}, 1, '... shared');
is($res->{lfsoptions}, 'ro,cache=1', '... options');

($res, $err) = call('create', { type => 'leilfs', storage => 's1', lfsmaster => 'x' });
like($err, qr/already defined/, 'a second storage with the same ID is refused');

# Changes

($res, $err) = call('update',
    { storage => 's1', lfsmaster => '192.0.2.7', lfsport => 9500, delete => 'lfsoptions' });
is($err, '', 'update master and port, delete the options');
is(stored('s1')->{lfsmaster}, '192.0.2.7', '... master');
is(stored('s1')->{lfsport}, 9500, '... port');
ok(!defined(stored('s1')->{lfsoptions}), '... no options');
is(stored('s1')->{lfssubfolder}, '/pve', '... the subfolder is as it was');

for my $fixed ([path => '/mnt/other'], [lfssubfolder => '/x']) {
    ($res, $err) = call('update', { storage => 's1', $fixed->@* });
    isnt($err, '', "update refuses to change $fixed->[0]");
}
for my $options ('a;b', 'DEBUG', 'ro,nonempty', 'SfsPort=1') {
    ($res, $err) = call('update', { storage => 's1', lfsoptions => $options });
    like($err, qr/lfsoptions '\Q$options\E' is not valid/, "update refuses lfsoptions '$options'");
}
($res, $err) = call('update', { storage => 's1', lfsmaster => 'a b' });
like($err, qr/lfsmaster/, 'update refuses a bad master');
is(stored('s1')->{lfsmaster}, '192.0.2.7', '... and the master is unchanged');

($res, $err) = call('update', { storage => 's1', shared => 0 });
is(stored('s1')->{shared}, 0, 'shared can be switched off');
($res, $err) = call('update', { storage => 's1', delete => 'shared' });
is(stored('s1')->{shared}, 1, 'and without the setting, the storage is shared again');

# Status and images, as pvestatd and the guest tools use them

my $info = PVE::Storage::storage_info(PVE::Storage::config());
ok($info->{s1}->{active}, 'status: active');
ok($info->{s1}->{shared}, 'status: shared');
is(scalar(read_lines($mount_log)), 1, 'still mounted once');

SKIP: {
    skip 'no /usr/bin/qemu-img', 6 if !-x '/usr/bin/qemu-img';

    my $cfg = PVE::Storage::config();
    for my $format (qw(raw qcow2 vmdk)) {
        my $volid = eval { PVE::Storage::vdisk_alloc($cfg, 's1', 100, $format, undef, 1024) };
        ok($volid && -e PVE::Storage::path($cfg, $volid), "allocate a $format image") or diag($@);
        eval { PVE::Storage::vdisk_free($cfg, $volid) } if $volid;
        ok($volid && !-e "$path/images/100/vm-100-disk-0.$format", "free the $format image");
    }
}

# Removal

($res, $err, $warnings) = call('delete', { storage => 's1' });
is($err, '', 'delete');
is($warnings, '', '... without warnings');
is_deeply([read_lines($umount_log)], [$path], 'the storage was unmounted');
ok(!stored('s1'), 'and is gone from the configuration');

# Settings in the forms of 0.1.x

unlink($mount_log);
my $old_options = '-o ro -o cache=1, x y=2';
($res, $err) = call('create', {
    type => 'leilfs',
    storage => 'old1',
    path => "$tmp/mnt/old1",
    lfsmaster => 'sfs_master_1.local',
    lfssubfolder => 'pve/',
    lfsoptions => $old_options,
});
is($err, '', 'create with settings in the forms of 0.1.x');
is_deeply(
    [read_lines($mount_log)],
    ["-H sfs_master_1.local -P 9421 -S /pve -o ro -o cache=1 -o x -o y=2 $tmp/mnt/old1"],
    'mounted with "-S /pve" and one "-o" per option',
);
is(stored('old1')->{lfsoptions}, $old_options, 'the options are stored as given');
call('delete', { storage => 'old1' });

# A configuration written by an earlier version, with a refused option

$storage_cfg .= "\nleilfs: old2\n\tpath $tmp/mnt/old2\n\tlfsmaster leil_master\n"
    . "\tlfsoptions big_writes, NonEmpty\n\tshared 1\n";
unlink($mount_log);
{
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    $info = PVE::Storage::storage_info(PVE::Storage::config());
    ok($info->{old2} && !$info->{old2}->{active}, 'the storage is known and not active');
    is(
        scalar(grep {
            m/unable to mount storage 'old2': lfsoptions 'big_writes, NonEmpty' is not valid: the mount option 'NonEmpty' is not allowed/
        } @warn),
        1,
        'the error names the storage and the option',
    ) or diag(@warn);
}
ok(!-e $mount_log && !-e "$tmp/mnt/old2", 'nothing was mounted or created');
($res, $err) = call('read', { storage => 'old2' });
is($res->{lfsoptions}, 'big_writes, NonEmpty', 'its options are still there');
($res, $err) = call('update', { storage => 'old2', nodes => $node });
is($err, '', 'other settings can be changed');
is(stored('old2')->{lfsoptions}, 'big_writes, NonEmpty', '... and the options stay');
($res, $err) = call('update', { storage => 'old2', lfsoptions => 'big_writes' });
is($err, '', 'the refused option can be removed');
$info = PVE::Storage::storage_info(PVE::Storage::config());
ok($info->{old2}->{active}, 'and the storage is mounted');

# The requests of the web form, as recorded by t/browser/form.test.js

($res, $err) = call('update', {
    storage => 'old2',
    lfsmaster => 'sfs_master_1.local',
    delete => 'lfsport,max-protected-backups,prune-backups',
    content => 'images',
    nodes => '',
    shared => '1',
    lfsoptions => 'big_writes',
    disable => '0',
});
is($err, '', 'the request of the edit form is accepted');
call('delete', { storage => 'old2' });

($res, $err) = call('create', {
    storage => 'form1',
    lfsmaster => 'leil-master.example.com',
    lfsport => '9500',
    lfssubfolder => '/pve',
    content => 'images,rootdir',
    nodes => '',
    path => "$tmp/mnt/form1",
    shared => '1',
    lfsoptions => 'ro,cache=1',
    type => 'leilfs',
    disable => '0',
    'prune-backups' => 'keep-all=1',
});
is($err, '', 'the request of the add form is accepted');
call('delete', { storage => 'form1' });

# Without leil-mount

{
    no warnings 'once';
    local @PVE::Storage::Custom::LeilFSPlugin::LEIL_MOUNT_PATHS =
        ("$tmp/nowhere/leil-mount", "$tmp/nowhere/sfsmount");
    ($res, $err) =
        call('create', { type => 'leilfs', storage => 's2', path => "$tmp/mnt/s2", lfsmaster => 'm' });
    like($err, qr/^create storage failed: leil-mount is not installed on node '\Q$node\E' \(looked for /,
        'create without leil-mount: a clear error');
    ok(!stored('s2'), 'and nothing stored');
}

done_testing();
