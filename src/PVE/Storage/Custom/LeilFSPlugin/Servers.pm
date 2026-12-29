package PVE::Storage::Custom::LeilFSPlugin::Servers;

# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# The servers of LeilFS (master, chunkserver, ...) that run on this Proxmox VE
# node, and the order in which systemd stops them.
#
# A node that shuts down has to stop its guests first, then the LeilFS mounts,
# then the servers of LeilFS, and then unmount the disks of the chunkserver.
# The plugin orders its mounts after remote-fs-pre.target. The services of the
# servers belong to other packages, or to the administrator, and know nothing
# of Proxmox VE. Without a setting, systemd stops them together with the
# guests. This module finds the services and writes that setting for them.
#
# Used by the command pve-leilfs only. Proxmox VE does not load this file as a
# storage plugin, because it is not directly in the directory 'Custom'.

use strict;
use warnings;

use File::Basename ();

use PVE::ProcFSTools;
use PVE::Tools ();

# The package variables are only changed by the test suite.
our $PROC = '/proc';
our $UNIT_DIR = '/etc/systemd/system';
our $SYSTEMCTL = '/usr/bin/systemctl';

my $TARGET = 'remote-fs-pre.target';
my $DROP_IN = 'pve-leilfs.conf';

# The programs, under their names since version 5.10.0 of LeilFS and before.
# The name of the service is not used to find them: it differs between packages.
my $PROGRAM_RE = qr/^(?:leil-|sfs)(master|chunkserver|metalogger|uraft)\z/;

# What can be written into a unit file without quoting.
my $UNIT_RE = qr/^[A-Za-z0-9_][A-Za-z0-9:_.\@-]*\.service\z/;
my $MOUNT_POINT_RE = qr!^(?:/[A-Za-z0-9_.+-]+)+\z!;

my sub read_first_lines {
    my ($file) = @_;

    open(my $fh, '<', $file) or return;
    my @lines = <$fh>;
    close($fh);
    chomp @lines;

    return @lines;
}

# Returns where a process belongs, as a pair of kind and name:
#   service    the service of this node that runs it
#   container  a container of Docker, Podman or the like
#   guest      the ID of a Proxmox VE container
#   none       something else, for example the shell of a user
my sub owner_of {
    my ($pid) = @_;

    my ($cgroup) = map { m/^0::(.*)\z/ ? $1 : () } read_first_lines("$PROC/$pid/cgroup");
    return ('none', '') if !defined($cgroup);

    return ('guest', $1) if $cgroup =~ m!^/lxc(?:\.monitor)?/([1-9][0-9]*)(?:/|\z)!;
    return ('container', '') if $cgroup =~ m!(?:^|[/:-])(?:docker|libpod|containerd|kubepods)\b!;
    return ('service', $1) if $cgroup =~ m!^/system\.slice/(?:.*/)?([^/]+\.service)\z!;

    return ('none', '');
}

# Returns the mount points, other than '/', that a process has files open on.
# The servers of LeilFS keep a lock file open on each of their disks and in
# the directory of their data.
my sub mount_points_in_use {
    my ($pid, $mount_points) = @_;

    my %found;
    for my $link (glob("$PROC/$pid/fd/*")) {
        my $file = readlink($link) // next;
        next if $file !~ m!^/! || $file =~ m!^/(?:dev|proc|run|sys)/!;

        my $best = '/';
        for my $mount_point (@$mount_points) {
            next if index($file, "$mount_point/") != 0;
            $best = $mount_point if length($mount_point) > length($best);
        }
        $found{$best} = 1 if $best ne '/';
    }

    return sort keys %found;
}

=head3 find

    my $servers = PVE::Storage::Custom::LeilFSPlugin::Servers::find();

Returns the servers of LeilFS that run on this node, as a list of hashes with
C<role> (for example C<chunkserver>), C<kind> (C<service>, C<container>,
C<guest> or C<none>), C<name> (of the service, or the ID of the guest) and
C<disks>, the mount points it uses.

=cut

sub find {
    my ($mountdata) = @_;

    $mountdata //= PVE::ProcFSTools::parse_proc_mounts();
    my @mount_points = grep { $_ ne '/' } map { $_->[1] } @$mountdata;

    my %servers;
    for my $dir (glob("$PROC/[0-9]*")) {
        my $pid = File::Basename::basename($dir);
        my $program = readlink("$dir/exe") // next;
        $program =~ s/ \(deleted\)\z//; # replaced by an upgrade since it started
        my ($role) = File::Basename::basename($program) =~ $PROGRAM_RE or next;

        my ($kind, $name) = owner_of($pid);
        # paths of a container are not those of the node
        my @disks = $kind eq 'service' ? mount_points_in_use($pid, \@mount_points) : ();

        my $server = $servers{"$role $kind $name"} //=
            { role => $role, kind => $kind, name => $name, disks => {} };
        $server->{disks}->{$_} = 1 for @disks;
    }

    return [
        map { { %{ $servers{$_} }, disks => [sort keys %{ $servers{$_}->{disks} }] } }
        sort keys %servers
    ];
}

my sub unit_property {
    my ($unit, $property) = @_;

    my $value = '';
    PVE::Tools::run_command(
        [$SYSTEMCTL, 'show', "--property=$property", '--value', '--', $unit],
        timeout => 5,
        errmsg => "systemctl show '$unit' failed",
        outfunc => sub { $value .= "$_[0] " },
        errfunc => sub { },
    );

    return split(' ', $value);
}

# Returns the mount points without which the unit does not start, as the keys of
# a hash. 'systemctl show' cannot print them.
my sub asserted_mount_points {
    my ($unit) = @_;

    my %found;
    PVE::Tools::run_command(
        [$SYSTEMCTL, 'cat', '--', $unit],
        timeout => 5,
        errmsg => "systemctl cat '$unit' failed",
        outfunc => sub {
            $found{$1} = 1 if $_[0] =~ m/^\s*AssertPathIsMountPoint\s*=\s*(\/\S*?)\/?\s*\z/;
        },
        errfunc => sub { },
    );

    return %found;
}

=head3 check

    my $problems = PVE::Storage::Custom::LeilFSPlugin::Servers::check($server);

Returns what is wrong in the settings of a server of the kind C<service>:

=over

=item *

C<order> is 1 if it is not stopped after the guests and the mounts

=item *

C<disks> is the list of the mount points that can be unmounted while it runs,
or that it can start without

=item *

C<required> is the list of the mount points of a chunkserver that stop all of
it when one of them fails, because of C<RequiresMountsFor>

=back

=cut

sub check {
    my ($server) = @_;

    my $unit = $server->{name};
    my $order = (grep { $_ eq $TARGET } unit_property($unit, 'Before')) ? 0 : 1;

    my %requires = map { $_ => 1 } unit_property($unit, 'RequiresMountsFor');
    my %wants = map { $_ => 1 } unit_property($unit, 'WantsMountsFor');
    my %asserts = asserted_mount_points($unit);

    my (@disks, @required);
    for my $disk ($server->{disks}->@*) {
        if (grep { $_ eq $disk || index($_, "$disk/") == 0 } keys %requires) {
            push @required, $disk if $server->{role} eq 'chunkserver';
            next;
        }
        next if $wants{$disk} && $asserts{$disk};
        # Without 'nofail' in /etc/fstab, a file system is mounted before and
        # unmounted after all normal services.
        next if grep { $_ eq 'local-fs.target' } unit_property($disk, 'Before');
        push @disks, $disk;
    }

    return { order => $order, disks => \@disks, required => \@required };
}

# Returns the text of the setting for a server.
sub drop_in {
    my ($server) = @_;

    my @disks = $server->{disks}->@*;
    my $text = <<"TEXT";
# Written by 'pve-leilfs servers --fix'. To undo it, delete this file and run
# 'systemctl daemon-reload'.
#
# When the node shuts down, stop this server of LeilFS after the guests and
# the LeilFS storages of Proxmox VE.
[Unit]
Wants=$TARGET
Before=$TARGET
TEXT
    # Not RequiresMountsFor: with it, one disk that fails stops the server, which
    # could go on with its other disks.
    $text .= "# Unmount these file systems later, and do not start without them.\n"
        . 'WantsMountsFor=' . join(' ', @disks) . "\n"
        . join('', map { "AssertPathIsMountPoint=$_\n" } @disks)
        if @disks;

    return $text;
}

=head3 fix

    my $file = PVE::Storage::Custom::LeilFSPlugin::Servers::fix($server);

Writes the setting for a server of the kind C<service> into a file of its own
next to the unit, and returns the name of the file. Call C<activate()> when
the files of all servers are written.

=cut

sub fix {
    my ($server) = @_;

    my $unit = $server->{name};
    die "cannot write a setting for the service '" . ($unit =~ s/[^\x20-\x7e]/?/gr) . "'\n"
        if $server->{kind} ne 'service' || $unit !~ $UNIT_RE;
    for my $disk ($server->{disks}->@*) {
        die "$unit: cannot write a setting for the mount point '"
            . ($disk =~ s/[^\x20-\x7e]/?/gr)
            . "', because of the characters in its name\n"
            if $disk !~ $MOUNT_POINT_RE;
    }

    my $dir = "$UNIT_DIR/$unit.d";
    mkdir($dir);
    PVE::Tools::file_set_contents("$dir/$DROP_IN", drop_in($server), 0644);

    return "$dir/$DROP_IN";
}

# Makes systemd use what fix() has written, for units that run. Starting a unit
# that runs does nothing to it, but starts the target it wants now: the order
# only counts for a target that is active. Returns 1 if it is.
sub activate {
    my (@units) = @_;

    my $run = sub {
        my (@args) = @_;
        PVE::Tools::run_command(
            [$SYSTEMCTL, @args],
            timeout => 30,
            errmsg => "systemctl $args[0] failed",
        );
    };
    $run->('daemon-reload');
    $run->('start', '--no-block', '--', @units);

    for (1 .. 20) {
        return 1 if grep { $_ eq 'active' } unit_property($TARGET, 'ActiveState');
        select(undef, undef, undef, 0.1);
    }
    return 0;
}

1;
