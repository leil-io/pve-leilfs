#!/usr/bin/perl

# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# Tests of PVE::Storage::Custom::LeilFSPlugin::Servers with a made-up /proc and
# a stand-in for systemctl. Changes nothing outside of a temporary directory.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

use lib dirname(__FILE__) . '/../src';

BEGIN {
    plan skip_all => 'needs the Perl modules of Proxmox VE'
        if !eval { require PVE::Tools; require PVE::ProcFSTools; 1 };
}
use PVE::Storage::Custom::LeilFSPlugin::Servers;

my $S = 'PVE::Storage::Custom::LeilFSPlugin::Servers';
my $tmp = tempdir(CLEANUP => 1);
{
    no warnings 'once';
    $PVE::Storage::Custom::LeilFSPlugin::Servers::PROC = "$tmp/proc";
    $PVE::Storage::Custom::LeilFSPlugin::Servers::UNIT_DIR = "$tmp/units";
    $PVE::Storage::Custom::LeilFSPlugin::Servers::SYSTEMCTL = "$tmp/systemctl";
}
make_path("$tmp/units", "$tmp/show");

sub write_file {
    my ($file, $text, $mode) = @_;
    make_path(dirname($file));
    open(my $fh, '>', $file) or die "$file: $!";
    print {$fh} $text;
    close($fh);
    chmod($mode, $file) if $mode;
}

sub slurp {
    my ($file) = @_;
    open(my $fh, '<', $file) or return undef;
    local $/;
    return <$fh>;
}

# systemctl show --property=P --value -- UNIT prints $tmp/show/P:UNIT with '/' as '-'
write_file("$tmp/systemctl", <<"SH", 0755);
#!/bin/sh
echo "\$*" >> "$tmp/calls"
[ "\$1" = show ] || exit 0
cat "$tmp/show/\${2#--property=}:\$(echo "\$5" | tr / -)" 2>/dev/null
exit 0
SH
sub property { write_file("$tmp/show/$_[1]:" . ($_[0] =~ tr!/!-!r), "$_[2]\n"); }

my $next_pid = 100;
sub process {
    my ($exe, $cgroup, @files) = @_;
    my $dir = "$tmp/proc/" . $next_pid++;
    make_path("$dir/fd");
    symlink($exe, "$dir/exe") if defined($exe);
    write_file("$dir/cgroup", "$cgroup\n") if defined($cgroup);
    my $fd = 0;
    symlink($_, "$dir/fd/" . $fd++) for '/dev/null', 'socket:[12345]', @files;
}

my $mounts = [
    map { ['/dev/x', $_, 'xfs', 'rw', 0, 0] }
        qw(/ /boot/efi /mnt/hd1 /mnt/hd10 /mnt/hd2 /mnt/hd2/inner /var/lib/leil)
];

is_deeply($S->can('find')->($mounts), [], 'no /proc, no servers');

process('/usr/bin/perl', '0::/system.slice/pvedaemon.service', '/mnt/hd1/x');
process(undef, '0::/');
process('/usr/bin/leil-mount', '0::/system.slice/pve-leilfs-mnt-pve-x.scope', '/dev/fuse');
is_deeply($S->can('find')->($mounts), [], 'other programs and the mount are no servers');

process(
    '/usr/sbin/leil-master', '0::/system.slice/some-master.service',
    '/var/lib/leil/metadata.lock', '/run/lock/x', '/proc/stat',
);
process(
    '/usr/sbin/leil-chunkserver (deleted)', '0::/system.slice/leil-chunkserver.service',
    '/mnt/hd1/.lock', '/mnt/hd10/chunks/.lock', '/mnt/hd2/inner/.lock', '/srv/x/.lock',
);
process('/usr/sbin/leil-chunkserver', '0::/system.slice/leil-chunkserver.service', '/mnt/hd1/00/c');
process('/usr/sbin/sfschunkserver', '0::/system.slice/docker-0123abcd.scope', '/mnt/hd1/.lock');
process('/usr/sbin/leil-master', '0::/docker/0123abcd', '/mnt/hd1/.lock');
process('/usr/sbin/leil-chunkserver', '0::/lxc/104/ns/system.slice/leil-chunkserver.service');
process('/usr/sbin/leil-metalogger', '0::/user.slice/user-0.slice/session-3.scope');
process('/usr/sbin/leil-uraft', "1:name=systemd:/x\n0::/system.slice/leil-uraft.service");

my $servers = $S->can('find')->($mounts);
is_deeply(
    [map { join(' ', $_->@{qw(role kind name)}, $_->{disks}->@*) } @$servers],
    [
        'chunkserver container ',
        'chunkserver guest 104',
        'chunkserver service leil-chunkserver.service /mnt/hd1 /mnt/hd10 /mnt/hd2/inner',
        'master container ',
        'master service some-master.service /var/lib/leil',
        'metalogger none ',
        'uraft service leil-uraft.service',
    ],
    'servers are found by program, with where they run and their mount points',
);
my ($chunkserver) = grep { $_->{name} eq 'leil-chunkserver.service' } @$servers;
my ($uraft) = grep { $_->{role} eq 'uraft' } @$servers;

# check()
my $check = $S->can('check');
is_deeply(
    $check->($chunkserver),
    { order => 1, disks => ['/mnt/hd1', '/mnt/hd10', '/mnt/hd2/inner'] },
    'nothing is set',
);
property('leil-chunkserver.service', 'Before', 'shutdown.target remote-fs-pre.target.d multi-user.target');
property('leil-chunkserver.service', 'RequiresMountsFor', '/mnt/hd1/data');
property('/mnt/hd10', 'Before', 'umount.target local-fs.target');
is_deeply(
    $check->($chunkserver),
    { order => 1, disks => ['/mnt/hd2/inner'] },
    'a disk is covered by a path on it, or because it has no nofail',
);
property('leil-chunkserver.service', 'Before', 'shutdown.target remote-fs-pre.target');
property('leil-chunkserver.service', 'RequiresMountsFor', '/mnt/hd1 /mnt/hd2/inner');
is_deeply($check->($chunkserver), { order => 0, disks => [] }, 'everything is set');

# drop_in() and fix()
like(
    $S->can('drop_in')->($chunkserver),
    qr/^\[Unit\]\nWants=remote-fs-pre\.target\nBefore=remote-fs-pre\.target\n(?:#.*\n)*RequiresMountsFor=\/mnt\/hd1 \/mnt\/hd10 \/mnt\/hd2\/inner\n\z/m,
    'the setting of a chunkserver',
);
unlike($S->can('drop_in')->($uraft), qr/RequiresMountsFor/, 'no line for disks without disks');

my $fix = $S->can('fix');
my $file = $fix->($chunkserver);
is($file, "$tmp/units/leil-chunkserver.service.d/pve-leilfs.conf", 'the file is next to the unit');
is(slurp($file), $S->can('drop_in')->($chunkserver), '... and has the setting');
is((stat($file))[2] & 07777, 0644, '... readable for everybody');
is($fix->($chunkserver), $file, 'it can be written again');

for my $case (
    ['../x.service', []],
    ['-x.service', []],
    ["a\nb.service", []],
    ['a b.service', []],
    ['x.service/../../y.service', []],
    ['x.scope', []],
    ['x.service', ['/mnt/a b']],
    ['x.service', ["/mnt/a\nExecStart=/bin/x"]],
    ['x.service', ['/mnt/%h']],
    ['x.service', ['/mnt/$x']],
) {
    my ($name, $disks) = @$case;
    my $ok = eval { $fix->({ role => 'master', kind => 'service', name => $name, disks => $disks }); 1 };
    ok(!$ok, 'refused: ' . (join(' ', $name, @$disks) =~ s/[^\x20-\x7e]/?/gr));
    like($@, qr/^[\x20-\x7e]*cannot write a setting for .*\n\z/, '... with a message on one line');
}
ok(!eval { $fix->({ role => 'master', kind => 'container', name => 'x.service', disks => [] }); 1 },
    'refused: a container');
is_deeply([map { s!.*/!!r } glob("$tmp/units/*")], ['leil-chunkserver.service.d'], 'nothing else was written');

# activate()
unlink("$tmp/calls");
property('remote-fs-pre.target', 'ActiveState', 'active');
is($S->can('activate')->('a.service', 'b.service'), 1, 'the target is active');
is_deeply(
    [grep { !/^show/ } split(/\n/, slurp("$tmp/calls"))],
    ['daemon-reload', 'start --no-block -- a.service b.service'],
    'systemd reads the files, and no service is stopped or restarted',
);
property('remote-fs-pre.target', 'ActiveState', 'inactive');
is($S->can('activate')->('a.service'), 0, 'the target is not active: a reboot is needed');

done_testing();
