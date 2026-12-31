#!/usr/bin/perl

# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# Tests of PVE::Storage::Custom::LeilFSPlugin::Servers with a made-up /proc and
# a stand-in for systemctl. Changes nothing outside of a temporary directory.

use strict;
use warnings;

use File::Basename qw(dirname);
use File::Path qw(make_path remove_tree);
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
    $PVE::Storage::Custom::LeilFSPlugin::Servers::ETC = "$tmp/etc";
    $PVE::Storage::Custom::LeilFSPlugin::Servers::UNIT_DIR = "$tmp/units";
    $PVE::Storage::Custom::LeilFSPlugin::Servers::SYSTEMCTL = "$tmp/systemctl";
    $PVE::Storage::Custom::LeilFSPlugin::Servers::SYSTEMD_RUN = "$tmp/systemd-run";
}
make_path("$tmp/units", "$tmp/show", "$tmp/etc");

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

# The stand-in for systemctl knows the units in $tmp/show, one file for each with
# lines 'Key=Value'. 'cat:<unit>' has what 'systemctl cat' prints.
write_file("$tmp/systemctl", <<"SH", 0755);
#!$^X
open(my \$calls, '>>', "$tmp/calls"); print \$calls "\@ARGV\n"; close(\$calls);
exit(1) if -e "$tmp/broken";
my (\$command, \@args) = \@ARGV;
exit(0) if \$command !~ /^(?:show|cat)\\z/;
my (\$options, \$units) = ('', []);
while (\@args) { my \$arg = shift(\@args); last if \$arg eq '--'; \$options = \$arg; }
my \$file = sub { my (\$name) = \@_; \$name =~ tr!/!-!; return "$tmp/show/\$name" };
if (\$command eq 'cat') { exec('cat', \$file->("cat:\$args[0]")); }
my (\$wanted) = \$options =~ /^--property=(.*)/;
for my \$unit (map { /\\*/ ? map { s!.*/!!r } glob("$tmp/show/\$_") : \$_ } \@args) {
    my %has = (Id => \$unit =~ m!^/! ? substr(\$unit, 1) =~ tr!/!-!r . '.mount' : \$unit);
    if (open(my \$fh, '<', \$file->(\$unit))) { while (<\$fh>) { chomp; my (\$k, \$v) = split(/=/, \$_, 2); \$has{\$k} = \$v } }
    print map({ "\$_=" . (\$has{\$_} // '') . "\n" } split(/,/, \$wanted)), "\n";
}
SH
write_file("$tmp/systemd-run", "#!/bin/sh\necho \"systemd-run \$*\" >> '$tmp/calls'\n[ ! -e '$tmp/no-target' ] || exit 0\necho ActiveState=active > '$tmp/show/remote-fs-pre.target'\n", 0755);
sub unit {
    my ($name, %has) = @_;
    my $file = "$tmp/show/" . ($name =~ tr!/!-!r);
    write_file($file, join('', map { "$_=$has{$_}\n" } sort keys %has));
}
sub unit_files { write_file("$tmp/show/cat:$_[0]", $_[1]); }

my $next_pid = 100;
sub process {
    my ($exe, $cgroup, @files) = @_;
    my $dir = "$tmp/proc/" . $next_pid++;
    make_path("$dir/fd");
    symlink($exe, "$dir/exe") if defined($exe);
    write_file("$dir/cgroup", "$cgroup\n") if defined($cgroup);
    my $fd = 0;
    symlink($_, "$dir/fd/" . $fd++) for '/dev/null', 'socket:[12345]', @files;
    return $dir;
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
process('/usr/sbin/somefs-uraft', '0::/system.slice/old-uraft.service'); # the name before 5.10.0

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
        'uraft service old-uraft.service',
    ],
    'servers are found by program, with where they run and their mount points',
);

# The list of disks of a chunkserver
{
    my ($chunkserver) = grep { $_->{name} eq 'leil-chunkserver.service' } @$servers;
    is($chunkserver->{paths}, undef, 'no configuration file, no list of disks');
    my $paths = sub {
        my ($found) = grep { $_->{name} eq 'leil-chunkserver.service' } $S->can('find')->($mounts)->@*;
        return $found->{paths};
    };
    write_file("$tmp/etc/old/sfshdd.cfg", "/mnt/old\n");
    is_deeply($paths->(), ['/mnt/old'], 'the list has its default name of before 5.10.0');
    write_file("$tmp/etc/leil/leil-hdd.cfg", <<'EOF');
# a comment

/mnt/hd1
*/mnt/hd2/inner/
 /mnt/nvme1 | /mnt/hdd1/
zonefs:/mnt/nvme1/a b | /mnt/smr1
*zonefs:/mnt/nvme2|/mnt/smr2
relative/path
EOF
    my $all = ['/mnt/hd1', '/mnt/hd2/inner', '/mnt/hdd1', '/mnt/nvme1', '/mnt/nvme1/a b', '/mnt/nvme2', '/mnt/smr1', '/mnt/smr2'];
    is_deeply($paths->(), $all, 'the default name wins, and all forms of a line are read');
    write_file("$tmp/etc/leil/leil-chunkserver.cfg", "# HDD_CONF_FILENAME = /x\nLABEL = _\n");
    is_deeply($paths->(), $all, '... also if the configuration file does not name it');
    write_file("$tmp/etc/leil/leil-chunkserver.cfg", "HDD_CONF_FILENAME = $tmp/etc/my list\n");
    is($paths->(), undef, 'a list that is not there');
    write_file("$tmp/etc/my list", "/mnt/hd10\n");
    is_deeply($paths->(), ['/mnt/hd10'], 'a list with another name');
    write_file("$tmp/etc/leil/leil-chunkserver.cfg", "HDD_CONF_FILENAME = $tmp/etc/my list  # disks of this node\n#HDD_CONF_FILENAME = /x\n");
    is_deeply($paths->(), ['/mnt/hd10'], '... and with a comment behind it');
}

# A node with one chunkserver and one master, for the report
my $node_mounts;
sub node {
    my (%node) = @_;
    remove_tree("$tmp/proc", "$tmp/show", "$tmp/units", "$tmp/etc");
    make_path("$tmp/show", "$tmp/units", "$tmp/etc");
    unlink("$tmp/$_") for qw(calls broken no-target);
    my @mounted = ($node{mounted} // ['/mnt/hd1', '/mnt/hd2'])->@*;
    $node_mounts = [map { ['/dev/x', $_, 'xfs', 'rw', 0, 0] } '/', @mounted];
    my $dir = process(
        '/usr/bin/leil-chunkserver', '0::/system.slice/cs.service',
        '/var/lib/leil/.lock', map { "$_/.lock" } ($node{uses} // \@mounted)->@*,
    );
    write_file("$dir/cmdline", join("\0", '/usr/bin/leil-chunkserver', '-c', "$tmp/etc/cs.cfg", 'start', ''));
    write_file("$tmp/etc/cs.cfg", "HDD_CONF_FILENAME = $tmp/etc/cs.hdd\n");
    write_file("$tmp/etc/cs.hdd", join('', map { "$_\n" } ($node{list} // \@mounted)->@*))
        if !$node{no_list};
    process('/usr/bin/leil-master', '0::/system.slice/ma.service', '/var/lib/leil/.lock');
    unit('remote-fs-pre.target', ActiveState => 'active');
    unit($_, Before => 'shutdown.target', After => 'network.target', LoadState => 'loaded') for 'cs.service', 'ma.service';
    unit_files($_, "# /etc/systemd/system/$_\n[Unit]\n") for 'cs.service', 'ma.service';
}
# The same node later, with other disks and a list that cannot be read. Units and
# settings stay.
sub node_files_without_list {
    my (%node) = @_;
    $node_mounts = [map { ['/dev/x', $_, 'xfs', 'rw', 0, 0] } '/', $node{mounted}->@*];
    unlink("$tmp/etc/cs.hdd");
    for my $dir (glob("$tmp/proc/*")) {
        next if readlink("$dir/exe") !~ m/chunkserver/;
        unlink(glob("$dir/fd/*"));
        my $fd = 3;
        symlink("$_/.lock", "$dir/fd/" . $fd++) for $node{uses}->@*;
    }
}
# Puts the file that fix() wrote where the stand-in for systemctl finds it.
sub reload {
    my ($name, %more) = @_;
    my $text = slurp("$tmp/units/$name.d/pve-leilfs.conf") // return;
    my ($wants) = $text =~ m/^WantsMountsFor=(.*)$/m;
    unit($name, Before => 'remote-fs-pre.target', After => 'network.target', WantsMountsFor => $wants // '', LoadState => 'loaded', %more);
    unit_files($name, "# /etc/systemd/system/$name\n[Unit]\n\n# $tmp/units/$name.d/pve-leilfs.conf\n$text");
}
my $report = sub { return $S->can('report')->($node_mounts) };
my $fix = $S->can('fix');
my $OK = 'on shutdown, it is stopped after the guests and the storages';
my $ORDER = 'on shutdown, it can be stopped before the guests';
my $DISK = 'can be unmounted while it runs, and it can start without it';
# compares the lines of a report, without the names of the services
sub lines_are {
    my ($found, $expected, $name) = @_;
    is_deeply(
        [map { "$_->[0] $_->[1]" =~ s/(?:chunkserver|master) \((..)\.service\)/$1/r } $found->{lines}->@*],
        $expected, $name,
    ) or diag(explain($found->{lines}));
}
sub outcome {
    my ($found) = @_;
    return join(' ', (map { "$_->{action}:$_->{unit}" } $found->{fixes}->@*), $found->{open} ? 'open' : ());
}

node();
my $r = $report->();
lines_are($r, ["warn cs: $ORDER", "warn cs: /mnt/hd1 $DISK", "warn cs: /mnt/hd2 $DISK", "warn ma: $ORDER"], 'nothing is set');
is(outcome($r), 'write:cs.service write:ma.service', '... and all of it can be corrected');
my ($lines, $errors) = $fix->($r);
is_deeply($errors, [], 'no errors');
is_deeply(
    $lines,
    [
        "wrote $tmp/units/cs.service.d/pve-leilfs.conf",
        '  the service now needs: /mnt/hd1 /mnt/hd2',
        "wrote $tmp/units/ma.service.d/pve-leilfs.conf",
        'The next shutdown of this node uses the new order.',
    ],
    'fix() says what it did',
);
like(
    slurp("$tmp/units/cs.service.d/pve-leilfs.conf"),
    qr/^\[Unit\]\nWants=remote-fs-pre\.target\nBefore=remote-fs-pre\.target\n(?:#.*\n)*WantsMountsFor=\/mnt\/hd1 \/mnt\/hd2\nAssertPathIsMountPoint=\/mnt\/hd1\nAssertPathIsMountPoint=\/mnt\/hd2\n\z/m,
    'the setting of a chunkserver',
);
unlike(slurp("$tmp/units/cs.service.d/pve-leilfs.conf"), qr/^RequiresMountsFor/m, '... with which one disk does not stop all of it');
unlike(slurp("$tmp/units/ma.service.d/pve-leilfs.conf"), qr/MountPoint|MountsFor/, 'no lines for disks without disks');
is((stat("$tmp/units/cs.service.d/pve-leilfs.conf"))[2] & 07777, 0644, 'readable for everybody');
is_deeply(
    [grep { !/^(?:show|cat)/ } split(/\n/, slurp("$tmp/calls"))],
    ['daemon-reload', 'systemd-run --quiet --collect --property=Wants=remote-fs-pre.target -- /usr/bin/true'],
    'systemd reads the files, and no service is started, stopped or restarted',
);
reload('cs.service');
reload('ma.service');
$r = $report->();
lines_are($r, ["ok cs: $OK", "ok ma: $OK"], 'everything is set');
is(outcome($r), '', '... and nothing is left to do');

# the target
unit('remote-fs-pre.target', ActiveState => 'inactive');
$r = $report->();
lines_are($r, [map { "warn $_: its order is set, but remote-fs-pre.target is not active yet" } qw(cs ma)], 'the target is not active');
is(outcome($r), 'start:cs.service start:ma.service', '... which can be corrected');
my $before = slurp("$tmp/units/cs.service.d/pve-leilfs.conf");
($lines) = $fix->($r);
is_deeply($lines, ['The next shutdown of this node uses the new order.'], '... without writing files');
write_file("$tmp/no-target", '');
unit('remote-fs-pre.target', ActiveState => 'inactive');
($lines) = $fix->($r);
is_deeply($lines, ['Reboot this node once. The shutdown after that uses the new order.'], '... or it needs a reboot');
unit('remote-fs-pre.target', ActiveState => 'active');

# a disk needs both lines, or has no nofail in /etc/fstab
my $cat = slurp("$tmp/show/cat:cs.service");
unit_files('cs.service', $cat =~ s/^(AssertPathIsMountPoint=\/mnt\/hd2)$/#$1\nAssertPathIsMountPoint=!\/mnt\/hd2/mr);
lines_are($report->(), ["ok cs: $OK", "warn cs: /mnt/hd2 $DISK", "ok ma: $OK"], 'one of the two lines is not enough');
unit('/mnt/hd2', Before => 'umount.target local-fs.target');
lines_are($report->(), ["ok cs: $OK", "ok ma: $OK"], '... but a disk without nofail needs none');
unit_files('cs.service', "$cat\n# /etc/x.conf\nAssertPathIsMountPoint=\n AssertPathIsMountPoint = /mnt/hd1/ \n");
unit('/mnt/hd2');
lines_are($report->(), ["ok cs: $OK", "warn cs: /mnt/hd2 $DISK", "ok ma: $OK"], 'an empty line takes back those before it');
unit_files('cs.service', $cat);

# RequiresMountsFor
reload('cs.service', RequiresMountsFor => '/var/lib/leil /mnt/hd1/data');
reload('ma.service', RequiresMountsFor => '/var/lib/leil');
$r = $report->();
lines_are(
    $r,
    ["ok cs: $OK", "warn cs: RequiresMountsFor stops all of it when /mnt/hd1 fails. Take this disk out of that line, 'systemctl cat cs.service' shows the file", "ok ma: $OK"],
    'RequiresMountsFor on a disk of a chunkserver is reported',
);
is(outcome($r), 'open', '... and is not something that fix() can correct');

# disks that are not mounted
node(mounted => ['/mnt/hd1'], list => ['/mnt/hd1', '/mnt/hd2/data', '/srv/x']);
write_file("$tmp/etc/fstab", "# /dev/z /srv xfs\n/dev/y /mnt/hd2/ xfs nofail 0 0\n/dev/s none swap sw 0 0\n/dev/r / ext4 defaults 0 1\n");
$r = $report->();
lines_are(
    $r,
    [
        'warn cs: /mnt/hd2 is in its list of disks, but it is not mounted',
        'warn cs: /srv/x in its list of disks is on the system disk. If a disk belongs there, mount it',
        "warn cs: $ORDER", "warn cs: /mnt/hd1 $DISK", "warn cs: /mnt/hd2 $DISK", "warn ma: $ORDER",
    ],
    'disks of the list that are not mounted are reported',
);
is(outcome($r), 'write:cs.service write:ma.service open', '... and stay open');
($lines) = $fix->($r);
is($lines->[1], '  the service now needs: /mnt/hd1 /mnt/hd2', 'the setting has the disk that is not mounted');
reload('cs.service');
reload('ma.service');
unlink("$tmp/etc/fstab");
lines_are(
    $report->(),
    ['warn cs: /mnt/hd2 is in its list of disks, but it is not mounted', 'warn cs: /srv/x in its list of disks is on the system disk. If a disk belongs there, mount it', "ok cs: $OK", "ok ma: $OK"],
    'a disk that failed is known from the setting, also without /etc/fstab',
);

# a disk that was taken out of the list
write_file("$tmp/etc/cs.hdd", "/mnt/hd1\n");
$r = $report->();
lines_are($r, ["ok cs: $OK", 'warn cs: it does not start without /mnt/hd2, which is not one of its disks', "ok ma: $OK"], 'a disk that was taken out is reported');
is(outcome($r), 'write:cs.service', '... and can be corrected');
$fix->($r);
unlike(slurp("$tmp/units/cs.service.d/pve-leilfs.conf"), qr/hd2/, '... by writing the file again');
reload('cs.service');
unit_files('ma.service', "# /etc/systemd/system/ma.service.d/override.conf\nBefore=remote-fs-pre.target\nAssertPathIsMountPoint=/mnt/hd1\n");
$r = $report->();
lines_are(
    $r,
    ["ok cs: $OK", "ok ma: $OK", 'warn ma: it does not start without /mnt/hd1, which is not one of its disks. Take it out of /etc/systemd/system/ma.service.d/override.conf'],
    'a disk of the chunkserver in the setting of the master is reported, with the file',
);
is(outcome($r), 'open', '... and other files are not changed');

# no list of disks
node(no_list => 1);
$r = $report->();
is($r->{lines}->[0]->[1], 'chunkserver (cs.service): its list of disks cannot be read. Only the disks that it uses now are checked', 'a list that cannot be read is reported');
is(outcome($r), 'write:cs.service write:ma.service open', '... and the disks in use are still protected');

# ... also not one that failed, and that only the setting still knows
node();
$fix->($report->());
reload($_) for 'cs.service', 'ma.service';
node_files_without_list(uses => ['/mnt/hd1'], mounted => ['/mnt/hd1', '/mnt/hd3']);
$r = $report->();
is(outcome($r), 'open', 'without a list, a disk that failed is not taken for one that was taken out');
node_files_without_list(uses => ['/mnt/hd1', '/mnt/hd3'], mounted => ['/mnt/hd1', '/mnt/hd3']);
$r = $report->();
is(outcome($r), 'write:cs.service open', '... and with a new disk, the setting is written again');
($lines) = $fix->($r);
is($lines->[1], '  the service now needs: /mnt/hd1 /mnt/hd2 /mnt/hd3', '... with the disk that failed');

# several servers in one service have one setting
sub both {
    my (%more) = @_;
    node(mounted => ['/mnt/hd1', '/mnt/hd2', '/mnt/md'], list => ['/mnt/hd1', '/mnt/hd2'], uses => ['/mnt/hd1', '/mnt/hd2']);
    for my $dir (glob("$tmp/proc/*")) {
        write_file("$dir/cgroup", "0::/system.slice/both.service\n");
        symlink('/mnt/md/metadata.lock', "$dir/fd/9") if readlink("$dir/exe") =~ m/master/;
    }
    unit('both.service', Before => 'shutdown.target', After => 'network.target', LoadState => 'loaded', %more);
    unit_files('both.service', "# /etc/systemd/system/both.service\n[Unit]\n");
}
my $BOTH = 'chunkserver and master (both.service)';
both();
$r = $report->();
is_deeply([map { $_->[1] } $r->{lines}->@*], ["$BOTH: $ORDER", map { "$BOTH: $_ $DISK" } qw(/mnt/hd1 /mnt/hd2 /mnt/md)], 'servers of one service are reported together');
is(outcome($r), 'write:both.service', '... and corrected with one file');
($lines) = $fix->($r);
is_deeply($lines, ["wrote $tmp/units/both.service.d/pve-leilfs.conf", '  the service now needs: /mnt/hd1 /mnt/hd2 /mnt/md', 'The next shutdown of this node uses the new order.'], '... that has the disks of all of them');
reload('both.service');
$r = $report->();
is_deeply([map { "$_->[0] $_->[1]" } $r->{lines}->@*], ["ok $BOTH: $OK"], 'the next run finds nothing');
is(outcome($r), '', '... and changes nothing');
both(RequiresMountsFor => '/mnt/md');
unlike(join("\n", map { $_->[1] } $report->()->{lines}->@*), qr/RequiresMountsFor/, 'a service may need the disk of its master');
both(RequiresMountsFor => '/mnt/md /mnt/hd2');
like(join("\n", map { $_->[1] } $report->()->{lines}->@*), qr/RequiresMountsFor stops all of it when \/mnt\/hd2 fails/, '... but not one disk of its chunkserver');

# ... and the chunkserver does not run now: its disks are not known, and stay
my $stop = sub {
    my ($program) = @_;
    remove_tree($_) for grep { readlink("$_/exe") =~ m/$program/ } glob("$tmp/proc/*");
};
both();
$fix->($report->());
reload('both.service');
$stop->('chunkserver');
$r = $report->();
is_deeply(
    [map { "$_->[0] $_->[1]" } $r->{lines}->@*],
    ["warn master (both.service): the chunkserver of this service does not run now. Its disks stay in the setting. Start it, or, if this service has none anymore, delete $tmp/units/both.service.d/pve-leilfs.conf and run 'pve-leilfs servers --fix'", "ok master (both.service): $OK"],
    'the chunkserver of a service with other servers is down: that is said',
);
is(outcome($r), 'open', '... and its disks are not taken for some that were taken out');
# a master can be in a service for a while only, for example after a failover
both();
$fix->($report->());
reload('both.service');
$stop->('master');
$r = $report->();
is(outcome($r), 'write:both.service', 'the disk of a master that is gone can be taken out');
($lines) = $fix->($r);
is($lines->[1], '  the service now needs: /mnt/hd1 /mnt/hd2', '... and the disks of the chunkserver stay');
unlike(slurp("$tmp/units/both.service.d/pve-leilfs.conf"), qr/\/mnt\/md/, '... without it');
# the setting is written again while the chunkserver is down
both();
$fix->($report->());
reload('both.service');
$stop->('chunkserver');
push @$node_mounts, ['/dev/x', '/mnt/md2', 'xfs', 'rw', 0, 0];
symlink('/mnt/md2/metadata.lock', (glob("$tmp/proc/*"))[0] . '/fd/8');
$r = $report->();
is(outcome($r), 'write:both.service open', 'a new disk of the master is written meanwhile');
($lines) = $fix->($r);
is($lines->[1], '  the service now needs: /mnt/hd1 /mnt/hd2 /mnt/md /mnt/md2', '... next to the disks of the chunkserver');
reload('both.service');
is(outcome($report->()), 'open', '... and the setting still knows that there was one');

# two chunkservers in one service, each with a list of its own
node(mounted => ['/mnt/hd1', '/mnt/hd2', '/mnt/hd3'], list => ['/mnt/hd1'], uses => ['/mnt/hd1']);
{
    my $dir = process('/usr/bin/leil-chunkserver', '0::/system.slice/cs.service', '/mnt/hd2/.lock');
    write_file("$dir/cmdline", join("\0", '/usr/bin/leil-chunkserver', "-c$tmp/etc/cs2.cfg", ''));
    write_file("$tmp/etc/cs2.cfg", "HDD_CONF_FILENAME = $tmp/etc/cs2.hdd\n");
    write_file("$tmp/etc/cs2.hdd", "/mnt/hd2\n/mnt/hd3\n");
    ($lines) = $fix->($report->());
    is($lines->[1], '  the service now needs: /mnt/hd1 /mnt/hd2 /mnt/hd3', 'the lists of two chunkservers in one service are joined');
    unlink("$tmp/etc/cs2.hdd");
    is($report->()->{open}, 1, '... and if one cannot be read, that is said');
    write_file("$tmp/etc/cs.hdd", "/mnt/hd1\n/mnt/hd4\n");
    write_file("$tmp/etc/fstab", "/dev/y /mnt/hd4 xfs nofail 0 0\n");
    $r = $report->();
    ok((grep { $_->[1] eq 'chunkserver (cs.service): /mnt/hd4 is in its list of disks, but it is not mounted' } $r->{lines}->@*),
        '... while the list of the other one still counts, also for a disk that is not mounted') or diag(explain($r->{lines}));
    ($lines) = $fix->($r);
    is($lines->[1], '  the service now needs: /mnt/hd1 /mnt/hd2 /mnt/hd4', '... which the setting gets, too');
}

# disks of the network, and services after remote-fs.target
for my $case (
    ['a disk with _netdev', 'mnt-hd2.mount', sub { unit('/mnt/hd2', After => 'remote-fs-pre.target') }],
    ['a service after remote-fs.target', 'remote-fs.target', sub { unit('cs.service', After => 'network.target remote-fs.target', LoadState => 'loaded'); unit('remote-fs.target', After => 'remote-fs-pre.target') }],
    ['a service after another one', 'x\x2dy.service', sub { unit('cs.service', After => 'a.service'); unit('a.service', After => '"x\\\\x2dy.service"'); unit('x\x2dy.service', After => 'remote-fs-pre.target') }],
    ['a service after the target', 'remote-fs-pre.target', sub { unit('cs.service', After => 'remote-fs-pre.target') }],
) {
    my ($name, $after, $prepare) = @$case;
    node();
    $prepare->();
    $r = $report->();
    is($r->{lines}->[0]->[1], "chunkserver (cs.service): $ORDER. '--fix' cannot set the order, because it is ordered after $after, see 'Network disks' in the user guide", "$name: the order cannot be set");
    is(outcome($r), 'write:ma.service open', '... and nothing is written for this service');
}
node();
$fix->($report->());
reload($_) for 'cs.service', 'ma.service';
unit('/mnt/hd2', After => 'remote-fs-pre.target');
$r = $report->();
lines_are(
    $r,
    ['warn cs: it is ordered before remote-fs-pre.target, but also after mnt-hd2.mount. systemd cannot do both: the server, or one of its disks, can be missing after a reboot', "ok ma: $OK"],
    'a cycle is reported',
);
is(outcome($r), 'remove:cs.service open', '... and the file that makes it can be removed');
($lines) = $fix->($r);
is_deeply($lines, ["removed $tmp/units/cs.service.d/pve-leilfs.conf"], '... which is all that fix() does');
ok(!-e "$tmp/units/cs.service.d/pve-leilfs.conf" && -e "$tmp/units/ma.service.d/pve-leilfs.conf", '... with this file only');

# the order against the mounts themselves
my %by_hand = (After => 'mnt-hd2.mount', WantsMountsFor => '/mnt/hd1 /mnt/hd2', LoadState => 'loaded');
unit('cs.service', Before => 'pve-leilfs-mnt-pve-a.scope', %by_hand);
unit_files('cs.service', "# /etc/x\nAssertPathIsMountPoint=/mnt/hd1\nAssertPathIsMountPoint=/mnt/hd2\n");
unit('pve-leilfs-mnt-pve-a.scope', ActiveState => 'active', After => 'remote-fs-pre.target cs.service ma.service', Description => "LeilFS mount of Proxmox VE storage 'a' on /mnt/pve/a");
$r = $report->();
lines_are($r, ["ok cs: $OK", "ok ma: $OK"], 'an order against the mounts of the storages is right, too');
unit('pve-leilfs-srv-b.scope', ActiveState => 'active', After => 'remote-fs-pre.target ma.service', Description => "LeilFS mount of Proxmox VE storage 'b' on /srv/b");
like($report->()->{lines}->[0]->[1], qr/can be stopped before the guests/, '... but not if one of them is not named');

# mounts of version 0.2.0
node();
$fix->($report->());
reload($_) for 'cs.service', 'ma.service';
unit('pve-leilfs-mnt-pve-a.scope', ActiveState => 'active', After => 'network-online.target', Description => "LeilFS mount of Proxmox VE storage 'a' on /mnt/pve/a");
unit('pve-leilfs-srv-b.scope', ActiveState => 'inactive', After => '');
$r = $report->();
lines_are(
    $r,
    ["ok cs: $OK", "ok ma: $OK", "warn storage 'a': was mounted by an earlier version of the plugin. The order counts for it after a remount, see 'pve-leilfs remount', or a reboot"],
    'a mount without the order is reported',
);
is(outcome($r), 'open', '... and is not something that fix() can correct');

# a server that did not start
node(mounted => ['/mnt/hd1'], list => ['/mnt/hd1']);
write_file("$tmp/units/$_.service.d/pve-leilfs.conf", '') for qw(gone away);
unit('gone.service', LoadState => 'loaded', ActiveState => 'inactive');
unit('away.service', LoadState => 'not-found');
unit_files('gone.service', "AssertPathIsMountPoint=/mnt/hd1\nAssertPathIsMountPoint=/mnt/hd7\n");
$r = $report->();
is_deeply([map { $_->[1] } grep { $_->[1] =~ m/^(?:gone|away)/ } $r->{lines}->@*], ['gone.service: does not run. It does not start without /mnt/hd7'], 'a server that does not run is reported');
ok($r->{open}, '... and stays open');

# systemctl does not answer
node();
write_file("$tmp/broken", '');
$r = $report->();
is(scalar($r->{lines}->@*), 1, 'one line if systemctl fails');
like($r->{lines}->[0]->[1], qr/^systemctl show failed/, '... which says so');
is(outcome($r), 'open', '... and is no success');
unlink("$tmp/show/cat:cs.service", "$tmp/broken");
$r = $report->();
like($r->{lines}->[0]->[1], qr/^chunkserver \(cs\.service\): systemctl cat failed/, 'one service without an answer');
is(outcome($r), 'write:ma.service open', '... does not hide the others');

# names
node(mounted => ['/mnt/a b', '/mnt/c@d:e,f=g']);
$r = $report->();
($lines, $errors) = $fix->($r);
is_deeply($errors, [], 'names with a space or @ can be written');
like(slurp("$tmp/units/cs.service.d/pve-leilfs.conf"), qr/^WantsMountsFor="\/mnt\/a b" \/mnt\/c\@d:e,f=g\nAssertPathIsMountPoint=\/mnt\/a b\nAssertPathIsMountPoint=\/mnt\/c\@d:e,f=g\n\z/m, '... as systemd reads them');
reload('cs.service');
reload('ma.service');
lines_are($report->(), ["ok cs: $OK", "ok ma: $OK"], '... and are found again');
for my $disk ("/mnt/a\nExecStart=/bin/x", '/mnt/%h', '/mnt/$x', '/mnt/a"b', '/mnt/a ', '/mnt/a\\b') {
    node(mounted => ['/mnt/hd1', $disk]);
    $r = $report->();
    my $shown = $disk =~ s/[^\x20-\x7e]/?/gr;
    ok((grep { $_->[1] eq "chunkserver (cs.service): cannot write a setting for the mount point '$shown', because of the characters in its name" } $r->{lines}->@*), "not written: '$shown'");
    is(outcome($r), 'write:ma.service open', '... but the other server is not affected');
    $fix->($r);
    is_deeply([map { s!.*/!!r } glob("$tmp/units/*")], ['ma.service.d'], '... and gets its file');
}
for my $name ('../x.service', '-x.service', "a\nb.service", 'a b.service', 'x.service/../../y.service', 'x.scope') {
    ($lines, $errors) = $fix->({ fixes => [{ unit => $name, action => 'write', disks => [] }, { unit => 'ma.service', action => 'write', disks => [] }] });
    like($errors->[0], qr/^cannot write a setting for '[\x20-\x7e]*'\z/, 'refused: ' . ($name =~ s/[^\x20-\x7e]/?/gr));
    is_deeply([$lines->[0], $lines->[-1]], ["wrote $tmp/units/ma.service.d/pve-leilfs.conf", 'The next shutdown of this node uses the new order.'], '... and the others are written and used');
}
is_deeply([map { s!.*/!!r } glob("$tmp/units/*")], ['ma.service.d'], 'nothing else was written');

# servers that are not services of the node
node();
process('/usr/bin/leil-chunkserver', '0::/system.slice/docker-0123abcd.scope');
process('/usr/bin/leil-chunkserver', '0::/lxc/104/ns/system.slice/x.service');
process('/usr/bin/leil-metalogger', '0::/user.slice/user-0.slice/session-3.scope');
$fix->($report->());
reload($_) for 'cs.service', 'ma.service';
$r = $report->();
is_deeply(
    [map { join(' ', $_->[0], (split(' ', $_->[1]))[0 .. 4]) } $r->{lines}->@*],
    [
        'info chunkserver: runs in a container.', 'warn chunkserver: runs in the guest',
        'ok chunkserver (cs.service): on shutdown, it', 'ok master (ma.service): on shutdown, it',
        'info metalogger: is not run by',
    ],
    'containers, guests and other processes are named',
);
is(outcome($r), '', '... and are nothing that is left to set');

done_testing();
