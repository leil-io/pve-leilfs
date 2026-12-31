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
# If a server cannot be ordered that way, because its disks come over the
# network, this module says so and changes nothing.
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
our $SYSTEMD_RUN = '/usr/bin/systemd-run';
our $ETC = '/etc';
our $EUID = $>;

my $TARGET = 'remote-fs-pre.target';
my $DROP_IN = 'pve-leilfs.conf';
my $SCOPES = 'pve-leilfs-*.scope'; # see scope_unit_name() of the plugin

# The programs, under their names since version 5.10.0 of LeilFS and before.
# The one for uRaft had another prefix then. The name of the service is not used
# to find them: it differs between packages.
my $PROGRAM_RE = qr/^(?:(?:leil-|sfs)(master|chunkserver|metalogger)|[a-z]+-?(uraft))\z/;

# What can be written into a unit file. '%' and '$' have a meaning there.
my $UNIT_RE = qr/^[A-Za-z0-9_][A-Za-z0-9:_.\@-]*\.service\z/;
my $NAME_RE = qr/[A-Za-z0-9_.,:=\@+~-](?:[A-Za-z0-9_.,:=\@+~ -]*[A-Za-z0-9_.,:=\@+~-])?/;
my $MOUNT_POINT_RE = qr!^(?:/$NAME_RE)+\z!;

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

# Returns the longest of the mount points that a path is on, undef for none.
my sub mount_point_of {
    my ($path, @mount_points) = @_;

    my $best;
    for my $mount_point (@mount_points) {
        next if $path ne $mount_point && index($path, "$mount_point/") != 0;
        $best = $mount_point if !defined($best) || length($mount_point) > length($best);
    }

    return $best;
}

# Returns the mount points, other than '/', that a process has files open on.
# The servers of LeilFS keep a lock file open on each of their disks and in
# the directory of their data. For a disk with the prefix 'zonefs:', that is
# only true for the place of its metadata.
my sub mount_points_in_use {
    my ($pid, $mount_points) = @_;

    my %found;
    for my $link (glob("$PROC/$pid/fd/*")) {
        my $file = readlink($link) // next;
        next if $file !~ m!^/! || $file =~ m!^/(?:dev|proc|run|sys)/!;
        my $mount_point = mount_point_of($file, @$mount_points) // next;
        $found{$mount_point} = 1;
    }

    return sort keys %found;
}

# Returns the paths in the list of disks of a chunkserver, see leil-hdd.cfg(5),
# or undef if the list cannot be read. It is named in the configuration file of
# the chunkserver, and that one on its command line, or both have their default
# names. Until version 5.10.0, these were other names in another directory.
my sub configured_disks {
    my ($pid) = @_;

    my ($command_line) = read_first_lines("$PROC/$pid/cmdline");
    my @args = split(/\0/, $command_line // '');
    my $config;
    for my $i (1 .. $#args) {
        $config = $args[$i] eq '-c' ? $args[$i + 1] : $1 if $args[$i] =~ m/^-c(.*)\z/;
    }
    return undef if defined($config) && $config !~ m!^/!;

    my $default = sub {
        my ($name) = @_;
        return (grep { -e $_ } "$ETC/leil/leil-$name.cfg", glob("$ETC/*/{leil-,sfs}$name.cfg"))[0];
    };
    $config //= $default->('chunkserver');

    my $list;
    if (defined($config)) {
        for my $line (read_first_lines($config)) {
            $list = $1 if $line =~ m/^\s*HDD_CONF_FILENAME\s*=\s*([^\s#].*?)\s*(?:\s#.*)?\z/;
        }
    }
    $list //= $default->('hdd') // return undef;

    return undef if !-r $list;
    my %paths;
    for my $line (read_first_lines($list)) {
        next if $line =~ m/^\s*(?:#|\z)/;
        # [*][<plugin>:]/path/to/metadata[ | /path/to/data]
        $line =~ s/^\s*\*?\s*(?:[A-Za-z0-9_]+:(?=\s*\/))?//;
        for my $path (split(/\s*\|\s*/, $line)) {
            $path =~ s!/*\s*\z!!;
            $paths{$path} = 1 if $path =~ m!^/!;
        }
    }

    return [sort keys %paths];
}

# Returns the mount points in /etc/fstab, also those that are not mounted.
my sub fstab_mount_points {
    my @found;
    for my $line (read_first_lines("$ETC/fstab")) {
        next if $line =~ m/^\s*#/;
        my (undef, $dir) = split(' ', $line);
        next if !defined($dir) || $dir !~ m!^/.!;
        $dir =~ s/\\([0-7]{3})/chr(oct($1))/ge;
        $dir =~ s!/+\z!!;
        push @found, $dir;
    }

    return @found;
}

=head3 find

    my $servers = PVE::Storage::Custom::LeilFSPlugin::Servers::find();

Returns the servers of LeilFS that run on this node, as a list of hashes with
C<role> (for example C<chunkserver>), C<kind> (C<service>, C<container>,
C<guest> or C<none>), C<name> (of the service, or the ID of the guest) and
C<disks>, the mount points it uses. A chunkserver also has C<paths>, the paths
in its list of disks, or undef there if the list cannot be read.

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
        my ($role) = grep { defined($_) } File::Basename::basename($program) =~ $PROGRAM_RE
            or next;

        my ($kind, $name) = owner_of($pid);
        # paths of a container are not those of the node
        my @disks = $kind eq 'service' ? mount_points_in_use($pid, \@mount_points) : ();

        my $server = $servers{"$role $kind $name"} //=
            { role => $role, kind => $kind, name => $name, disks => {} };
        $server->{disks}->{$_} = 1 for @disks;
        if ($role eq 'chunkserver' && $kind eq 'service') {
            # one service can run several of them, each with a list of its own
            my $paths = configured_disks($pid);
            if ($paths) {
                my %all = map { $_ => 1 } @$paths, ($server->{paths} // [])->@*;
                $server->{paths} = [sort keys %all];
            } else {
                $server->{unknown_paths} = 1;
            }
        }
    }

    return [
        map { { %{ $servers{$_} }, disks => [sort keys %{ $servers{$_}->{disks} }] } }
        sort keys %servers
    ];
}

# Splits a value of 'systemctl show' into its words. Those with special
# characters are in quotes there.
my sub words {
    my ($value) = @_;

    my @words;
    while (($value // '') =~ m/"((?:[^"\\]|\\.)*)"|(\S+)/g) {
        my ($quoted, $plain) = ($1, $2);
        push @words, defined($quoted) ? $quoted =~ s/\\(.)/$1/gr : $plain;
    }

    return @words;
}

# Returns the given properties, and 'Id', of units as a list of hashes in the
# order of the units. A mount point stands for its mount unit.
my sub show {
    my ($properties, @units) = @_;

    my @found;
    PVE::Tools::run_command(
        [$SYSTEMCTL, 'show', '--property=' . join(',', 'Id', @$properties), '--', @units],
        timeout => 10,
        errmsg => 'systemctl show failed',
        outfunc => sub {
            my ($key, $value) = $_[0] =~ m/^([A-Za-z]+)=(.*)\z/ or return;
            push @found, {} if !@found || exists($found[-1]->{$key});
            $found[-1]->{$key} = $value;
        },
        errfunc => sub { },
    );

    return @found;
}

# Returns the mount points without which the unit does not start, as a hash
# with the file that says so. 'systemctl show' cannot print them.
my sub asserted_mount_points {
    my ($unit) = @_;

    my ($file, %found) = ('');
    PVE::Tools::run_command(
        [$SYSTEMCTL, 'cat', '--', $unit],
        timeout => 10,
        errmsg => 'systemctl cat failed',
        outfunc => sub {
            my ($line) = @_;
            if ($line =~ m!^# (/\S+)\z!) {
                $file = $1;
            } elsif ($line =~ m/^\s*AssertPathIsMountPoint\s*=\s*(.*?)\s*\z/) {
                my $value = $1;
                if ($value eq '') {
                    %found = ();
                } elsif ($value =~ m!^(/.*?)/*\z!) {
                    $found{$1} = $file;
                }
            }
        },
        errfunc => sub { },
    );

    return \%found;
}

# Returns the name of the unit that a service or one of its disks waits for and
# that itself waits for the target, or of the target, or undef. If there is one,
# the service cannot be ordered before the target: systemd would find a cycle,
# and leave out one of the units in it, for example the mount of a disk. That is
# the case for a disk with '_netdev' in /etc/fstab, and for a service that is
# ordered after remote-fs.target.
my sub after_target {
    my (@units) = @_;

    my %seen;
    my $first = 1;
    while (@units) {
        my @next;
        for my $unit (show(['After'], @units)) {
            for my $after (words($unit->{After})) {
                return $first && $unit->{Id} !~ m/\.mount\z/ ? $TARGET : $unit->{Id}
                    if $after eq $TARGET;
                push @next, $after if !$seen{$after}++ && $after !~ m/\.(?:device|slice)\z/;
            }
        }
        @units = @next;
        $first = 0;
    }

    return undef;
}

my sub own_file {
    my ($unit) = @_;
    return "$UNIT_DIR/$unit.d/$DROP_IN";
}

# In our file for a service that had a chunkserver when it was written. If other
# servers of the service run, but not the chunkserver, its disks cannot be seen.
my $CHUNKSERVER_NOTE = '# A chunkserver runs in this service.';

my sub had_chunkserver {
    my ($unit) = @_;
    return scalar(grep { $_ eq $CHUNKSERVER_NOTE } read_first_lines(own_file($unit)));
}

my sub printable {
    my ($text) = @_;
    return $text =~ s/[^\x20-\x7e]/?/gr;
}

# Looks at the settings of a service with one or more servers. It has one
# setting for all of them, so that needs the disks of all of them. Returns what
# was found as a list of level and text, what fix() can do about it ('write' or
# 'remove' the file, 'start' the target, or undef), whether something is left
# that fix() does not do, and the mount points of all disks.
my sub check {
    my ($unit, $servers, $mounted, $scopes, $target_is_active) = @_;

    my ($chunkserver) = grep { $_->{role} eq 'chunkserver' } @$servers;
    my $own_file = own_file($unit);
    my (@lines, $write, $open);
    my $fixable = sub { push @lines, ['warn', $_[0]]; $write = 1; };
    my $by_hand = sub { push @lines, ['warn', $_[0]]; $open = 1; };

    my ($settings) = show([qw(Before RequiresMountsFor WantsMountsFor)], $unit);
    my %before = map { $_ => 1 } words($settings->{Before});
    my %wants = map { $_ => 1 } words($settings->{WantsMountsFor});
    my @requires = words($settings->{RequiresMountsFor});
    my $asserts = asserted_mount_points($unit);

    # Its disks are those that it uses, and those in its list. A disk that is not
    # mounted is known from /etc/fstab, or from the settings of the service.
    my %is_mounted = map { $_ => 1 } @$mounted;
    my %disks = map { $_ => 1 } map { $_->{disks}->@* } @$servers;
    my %of_chunkserver = map { $_ => 1 } $chunkserver ? $chunkserver->{disks}->@* : ();
    my $all_known = 1;
    if ($chunkserver && $chunkserver->{unknown_paths}) {
        $by_hand->('its list of disks cannot be read. Only the disks that it uses now are checked');
        $all_known = 0;
    }
    if (!$chunkserver && had_chunkserver($unit)) {
        $by_hand->('the chunkserver of this service does not run now. Its disks stay in the setting.'
            . " Start it, or, if this service has none anymore, delete $own_file and run"
            . " 'pve-leilfs servers --fix'");
        $all_known = 0;
    }
    # what is not in use can have failed, and stays in the setting
    if (!$all_known) {
        $disks{$_} = 1 for grep { $asserts->{$_} eq $own_file } keys %$asserts;
    }
    if ($chunkserver) {
        my @known = (@$mounted, fstab_mount_points(), keys %$asserts);
        for my $path (($chunkserver->{paths} // [])->@*) {
            my $disk = mount_point_of($path, @known);
            if (!defined($disk)) {
                $by_hand->("$path in its list of disks is on the system disk. If a disk belongs"
                    . ' there, mount it');
                next;
            }
            $disks{$disk} = $of_chunkserver{$disk} = 1;
            $by_hand->("$disk is in its list of disks, but it is not mounted") if !$is_mounted{$disk};
        }
    }
    my @disks = sort keys %disks;

    my $after = after_target($unit, @disks);
    my $uses_target = $before{$TARGET};
    # the order against the mounts themselves, which the user guide has for
    # servers that cannot be ordered before the target
    my $uses_scopes = !$uses_target
        && (grep { m/^pve-leilfs-.*\.scope\z/ } keys %before)
        && !(grep { !$_->{after}->{$unit} } @$scopes);

    my $action;
    if ($uses_target && defined($after)) {
        push @lines,
            [
                'warn',
                "it is ordered before $TARGET, but also after $after. systemd cannot do both:"
                    . ' the server, or one of its disks, can be missing after a reboot',
            ];
        if (-e $own_file) {
            $action = 'remove';
        }
        $open = 1;
    } elsif ($uses_target || $uses_scopes) {
        if ($uses_target && !$target_is_active) {
            push @lines, ['warn', "its order is set, but $TARGET is not active yet"];
            $action = 'start';
        } else {
            push @lines,
                ['ok', 'on shutdown, it is stopped after the guests and the storages'];
        }
    } elsif (defined($after)) {
        $by_hand->("on shutdown, it can be stopped before the guests. '--fix' cannot set the order,"
            . " because it is ordered after $after, see 'Network disks' in the user guide");
    } else {
        $fixable->('on shutdown, it can be stopped before the guests');
    }

    my %before_local;
    my @mounts = @disks ? show(['Before'], @disks) : ();
    for my $i (0 .. $#mounts) {
        $before_local{ $disks[$i] } = 1
            if grep { $_ eq 'local-fs.target' } words($mounts[$i]->{Before});
    }
    for my $disk (@disks) {
        if (grep { $_ eq $disk || index($_, "$disk/") == 0 } @requires) {
            $by_hand->("RequiresMountsFor stops all of it when $disk fails. Take this disk out of"
                . " that line, 'systemctl cat $unit' shows the file")
                if $of_chunkserver{$disk};
            next;
        }
        next if $wants{$disk} && $asserts->{$disk};
        # Without 'nofail' in /etc/fstab, a file system is mounted before and
        # unmounted after all normal services.
        next if $before_local{$disk};
        my $text = "$disk can be unmounted while it runs, and it can start without it";
        defined($after) ? $by_hand->($text) : $fixable->($text);
    }
    for my $disk ($all_known ? sort keys %$asserts : ()) {
        next if $disks{$disk};
        my $text = "it does not start without $disk, which is not one of its disks";
        if ($asserts->{$disk} eq $own_file && !defined($after)) {
            $fixable->($text);
        } else {
            $by_hand->("$text. Take it out of $asserts->{$disk}");
        }
    }

    if ($write) {
        my @bad = grep { $_ !~ $MOUNT_POINT_RE } @disks;
        if ($unit !~ $UNIT_RE) {
            $by_hand->('cannot write a setting for a service with this name');
        } elsif (@bad) {
            $by_hand->("cannot write a setting for the mount point '$_', because of the characters"
                . ' in its name')
                for @bad;
        } else {
            $action = 'write';
        }
    }

    return {
        lines => \@lines,
        action => $action,
        open => $open,
        disks => \@disks,
        chunkserver => $chunkserver || had_chunkserver($unit) ? 1 : 0,
    };
}

=head3 report

    my $report = PVE::Storage::Custom::LeilFSPlugin::Servers::report();

Looks at all servers of LeilFS on this node and returns a hash with C<lines>,
the findings as pairs of a level (C<ok>, C<info> or C<warn>) and a text,
C<fixes>, what C<fix()> can do about them, and C<open>, which is true if there
is something that it cannot do.

=cut

sub report {
    my ($mountdata) = @_;

    $mountdata //= PVE::ProcFSTools::parse_proc_mounts();
    my @mounted = grep { $_ ne '/' } map { $_->[1] } @$mountdata;

    my $report = { lines => [], fixes => [], open => 0 };
    my $add = sub { push $report->{lines}->@*, [$_[0], printable($_[1])]; };

    my $servers = find($mountdata);
    my %running = map { $_->{name} => 1 } grep { $_->{kind} eq 'service' } @$servers;
    my @stopped = grep { !$running{$_} }
        map { File::Basename::basename(File::Basename::dirname($_)) =~ s/\.d\z//r }
        glob("$UNIT_DIR/*.service.d/$DROP_IN");

    my (@scopes, $target_is_active);
    my $asked = eval {
        if (%running) {
            for my $scope (show([qw(After ActiveState Description)], $SCOPES)) {
                next if ($scope->{ActiveState} // '') ne 'active';
                push @scopes, { %$scope, after => { map { $_ => 1 } words($scope->{After}) } };
            }
            my ($target) = show(['ActiveState'], $TARGET);
            $target_is_active = ($target->{ActiveState} // '') eq 'active';
        }
        1;
    };
    if (!$asked) {
        chomp(my $err = $@);
        $add->('warn', $err);
        $report->{open} = 1;
        return $report;
    }

    my %of_service;
    push $of_service{ $_->{name} }->@*, $_ for grep { $_->{kind} eq 'service' } @$servers;

    for my $server (@$servers) {
        my ($role, $kind, $name) = @$server{qw(role kind name)};
        if ($kind eq 'container') {
            $add->('info', "$role: runs in a container. Set the order for the service that runs"
                . ' the containers, for example docker.service, see the user guide');
            next;
        } elsif ($kind eq 'guest') {
            $add->('warn', "$role: runs in the guest $name of this node. This node stops it"
                . ' together with the other guests, which may still need it');
            next;
        } elsif ($kind ne 'service') {
            $add->('info', "$role: is not run by a service, so its order cannot be set");
            next;
        }

        my $together = delete($of_service{$name}) // next; # reported with another one
        $role = join(' and ', map { $_->{role} } @$together);
        my $result = eval { check($name, $together, \@mounted, \@scopes, $target_is_active) };
        if (!$result) {
            chomp(my $err = $@);
            $result = { lines => [['warn', $err]], open => 1 };
        }
        $add->($_->[0], "$role ($name): $_->[1]") for $result->{lines}->@*;
        $report->{open} = 1 if $result->{open};
        push $report->{fixes}->@*,
            { unit => $name, map { $_ => $result->{$_} } qw(action disks chunkserver) }
            if $result->{action};
    }

    # A server that systemd did not start again has no process to be found by.
    my %is_mounted = map { $_ => 1 } @mounted;
    for my $unit (@stopped) {
        my $missing = eval {
            my ($state) = show([qw(LoadState ActiveState)], $unit);
            return undef if ($state->{LoadState} // '') ne 'loaded';
            [grep { !$is_mounted{$_} } sort keys asserted_mount_points($unit)->%*];
        } // next;
        $add->('warn', "$unit: does not run"
            . (@$missing ? '. It does not start without ' . join(', ', @$missing) : ''));
        $report->{open} = 1;
    }

    for my $scope (@scopes) {
        next if $scope->{after}->{$TARGET} || !grep { !$scope->{after}->{$_} } keys %running;
        my ($storeid) = ($scope->{Description} // '') =~ m/ storage '([^']+)' /;
        $add->('warn', "storage '" . ($storeid // $scope->{Id}) . "': was mounted by an earlier"
            . ' version of the plugin. The order counts for it after a remount, see'
            . " 'pve-leilfs remount', or a reboot");
        $report->{open} = 1;
    }

    return $report;
}

# Returns the text of the setting for a service. $chunkserver says whether a
# chunkserver is one of its servers.
sub drop_in {
    my ($disks, $chunkserver) = @_;

    my @disks = @$disks;
    my $note = $chunkserver ? "$CHUNKSERVER_NOTE\n" : '';
    my $text = <<"TEXT";
# Written by 'pve-leilfs servers --fix'. To undo it, delete this file and run
# 'systemctl daemon-reload'.
#
# When the node shuts down, stop this server of LeilFS after the guests and
# the LeilFS storages of Proxmox VE.
${note}[Unit]
Wants=$TARGET
Before=$TARGET
TEXT
    # Not RequiresMountsFor: with it, one disk that fails stops the server, which
    # could go on with its other disks.
    $text .= "# Unmount these file systems later, and do not start without them.\n"
        . 'WantsMountsFor=' . join(' ', map { m/ / ? "\"$_\"" : $_ } @disks) . "\n"
        . join('', map { "AssertPathIsMountPoint=$_\n" } @disks)
        if @disks;

    return $text;
}

=head3 fix

    my ($lines, $errors) = PVE::Storage::Custom::LeilFSPlugin::Servers::fix($report);

Does what C<report()> found out can be done: writes the setting for a server
into a file of its own next to the unit, or removes that file again, and makes
systemd use it. No server is started, stopped or restarted. Returns what was
done, and what failed. What fails for one server does not stop the others.

=cut

sub fix {
    my ($report) = @_;

    my (@lines, @errors);
    my $try = sub {
        my ($code) = @_;
        return 1 if eval { $code->(); 1 };
        push @errors, printable($@ =~ s/\s+\z//r);
        return 0;
    };

    my $use_target;
    for my $fix ($report->{fixes}->@*) {
        my ($unit, $action, $disks, $chunkserver) = @$fix{qw(unit action disks chunkserver)};
        $try->(sub {
            die "cannot write a setting for '$unit'\n"
                if grep { $_ !~ $MOUNT_POINT_RE } @$disks or $unit !~ $UNIT_RE;
            my $file = own_file($unit);
            if ($action eq 'write') {
                mkdir(File::Basename::dirname($file));
                PVE::Tools::file_set_contents($file, drop_in($disks, $chunkserver), 0644);
                push @lines, "wrote $file";
                push @lines, '  the service now needs: ' . join(' ', @$disks) if @$disks;
            } elsif ($action eq 'remove') {
                unlink($file) or die "cannot remove $file: $!\n";
                push @lines, "removed $file";
                return;
            }
            $use_target = 1;
        });
    }

    my $run = sub {
        my (@command) = @_;
        PVE::Tools::run_command(
            \@command,
            timeout => 30,
            errmsg => File::Basename::basename($command[0]) . ' failed',
        );
    };
    $try->(sub { $run->($SYSTEMCTL, 'daemon-reload') }) or return (\@lines, \@errors);
    return (\@lines, \@errors) if !$use_target;

    # The order only counts for a target that is active. It cannot be started
    # by hand, only be wanted by something. A start of the servers would do that,
    # but also mount the disks that are missing, under a running server.
    $try->(sub {
        $run->($SYSTEMD_RUN, '--quiet', '--collect', "--property=Wants=$TARGET", '--', '/usr/bin/true');
    });
    my $active;
    for (1 .. 20) {
        my ($target) = eval { show(['ActiveState'], $TARGET) };
        last if $active = ($target->{ActiveState} // '') eq 'active';
        select(undef, undef, undef, 0.1);
    }
    push @lines, $active
        ? 'The next shutdown of this node uses the new order.'
        : 'Reboot this node once. The shutdown after that uses the new order.';

    return (\@lines, \@errors);
}

1;
