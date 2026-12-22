package PVE::Storage::Custom::LeilFSPlugin;

use strict;
use warnings;

use PVE::Tools qw(run_command);
use PVE::ProcFSTools;
use PVE::Storage::Plugin;
use File::Path;
use POSIX qw(strftime);
use IO::File;

use base qw(PVE::Storage::Plugin);

sub type { return 'leilfs'; }
sub api { return 13; }

sub log_debug {
    my ($msg) = @_;
    my $logfile = '/var/log/pve-leilfs.log';
    my $timestamp = POSIX::strftime('%Y-%m-%d %H:%M:%S', localtime);
    my $fh = IO::File->new(">> $logfile");
    if ($fh) {
        print $fh "$timestamp: $msg\n";
        $fh->close;
    }
}

# Packages install the client in /usr/bin, source builds in /usr/local/bin.
# Clients older than 5.10.0 only provide the sfsmount name.
my @MOUNT_BINARIES = qw(
    /usr/bin/leil-mount
    /usr/local/bin/leil-mount
    /usr/bin/sfsmount
    /usr/local/bin/sfsmount
);

sub find_mount_binary {
    for my $bin (@MOUNT_BINARIES) {
        return $bin if -f $bin && -x _;
    }
    die "LeilFS client not found, looked for: " . join(', ', @MOUNT_BINARIES) . "\n";
}

sub leilfs_is_mounted {
    my ($master, $port, $mountpoint, $mountdata, $subdir) = @_;
    
    $mountdata = PVE::ProcFSTools::parse_proc_mounts() if !$mountdata;
    
    $subdir ||= '';
    $subdir =~ s|^/+||;
    
    my $subdir_pattern = ($subdir ne '') ? "\Q/$subdir\E" : "";

    return $mountpoint if grep {
        (defined($_->[2]) && $_->[2] =~ /^fuse/) &&
        (defined($_->[0]) && $_->[0] =~ /^\Q$master\E\Q:\E\Q$port\E(?:$subdir_pattern)?\/?$/) &&
        (defined($_->[1]) && $_->[1] eq $mountpoint)
    } @$mountdata;

    return undef;
}

sub plugindata {
    return {
        content => [
            { images => 1, rootdir => 1, vztmpl => 1, iso => 1, backup => 1, snippets => 1 },
            { images => 1 }
        ],
        format => [ { raw => 1, qcow2 => 1, vmdk => 1 } , 'raw' ],
    };
}

sub properties {
    return {
        lfsmaster => { description => "LeilFS Master host", type => 'string', },
        lfsport => { description => "LeilFS Port", type => 'integer', default => 9421, optional => 1, },
        lfssubfolder => { description => "Subfolder", type => 'string', optional => 1, },
        lfsoptions => { description => "LeilFS mount options", type => 'string', optional => 1, },
    };
}

sub options {
    return {
        path => { fixed => 1 },
        'prune-backups' => { optional => 1 },
        'max-protected-backups' => { optional => 1 },
        lfsmaster => { fixed => 0 },
        lfsport => { optional => 1 },
        lfssubfolder => { optional => 1 },
        lfsoptions => { optional => 1 },
        shared => { optional => 1 },
        disable => { optional => 1 },
        content => { optional => 1 },
    };
}

sub check_mounted {
    my ($class, $storeid, $scfg, $cache) = @_;
    
    my $path = $scfg->{path};
    my $master = $scfg->{lfsmaster};
    my $port = $scfg->{lfsport} || 9421;
    my $subdir = $scfg->{lfssubfolder};

    $cache->{mountdata} = PVE::ProcFSTools::parse_proc_mounts() if !$cache->{mountdata};

    return leilfs_is_mounted($master, $port, $path, $cache->{mountdata}, $subdir);
}

sub activate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    my $path = $scfg->{path};
    
    if ($class->check_mounted($storeid, $scfg, $cache)) {
        return $class->SUPER::activate_storage($storeid, $scfg, $cache);
    }

    log_debug("Activating storage '$storeid'...");
    File::Path::make_path($path) if !-d $path;

    my $master = $scfg->{lfsmaster} // die "lfsmaster is not defined";
    my $port = $scfg->{lfsport} || 9421;
    my $subdir = $scfg->{lfssubfolder} || "/";
    
    $subdir = "/$subdir" if $subdir !~ m|^/|;
    $subdir =~ s|^//+|/|;

    my $cmd = [find_mount_binary(), '-H', $master, '-P', $port, '-S', $subdir];

    if (my $options = $scfg->{lfsoptions}) {
    foreach my $opt (split(/[ ,]+/, $options)) {
        next if !$opt || $opt eq '-o';
        push @$cmd, "-o", $opt;
    }
}
    push @$cmd, $path;

    log_debug("Executing mount: " . join(' ', @$cmd));

    eval { run_command($cmd, errmsg => "LeilFS mount error"); };
    if (my $err = $@) {
        log_debug("Mount failed: $err");
        die "Failed to mount LeilFS '$storeid': $err\n";
    }

    return $class->SUPER::activate_storage($storeid, $scfg, $cache);
}

sub deactivate_storage {
    my ($class, $storeid, $scfg, $cache) = @_;

    if ($class->check_mounted($storeid, $scfg, $cache)) {
        my $path = $scfg->{path};
        log_debug("Deactivating (unmounting) storage '$storeid' at $path");
        run_command(['/usr/bin/umount', $path], errmsg => "LeilFS unmount error");
    }
}

sub on_delete_hook {
    my ($class, $storeid, $scfg) = @_;
    log_debug("Removing storage '$storeid'");
    eval { $class->deactivate_storage($storeid, $scfg); };
    return;
}

sub on_add_hook {
    my ($class, $storeid, $scfg, %sensitive) = @_;
    $scfg->{shared} = 1;
    return undef;
}

sub get_volume_attribute {
    my ($class, $scfg, $storeid, $volname, $attribute) = @_;
    return $class->SUPER::get_volume_attribute($scfg, $storeid, $volname, $attribute);
}

sub update_volume_attribute {
    my ($class, $scfg, $storeid, $volname, $attribute, $value) = @_;
    return $class->SUPER::update_volume_attribute($scfg, $storeid, $volname, $attribute, $value);
}

sub volume_resize {
    my ($class, $scfg, $storeid, $volname, $size, $running) = @_;
    my $full_path = $class->filesystem_path($scfg, $volname);
    run_command(['/usr/bin/truncate', '-s', ($size * 1024), $full_path]);
    return undef;
}

sub volume_has_feature {
    my ($class, $scfg, $feature, $storeid, $volname, $snapname, $running, $opts) = @_;
    my $features = {
        snapshot => { current => { qcow2 => 1, raw => 1 }, snap => { qcow2 => 1, raw => 1 } },
        clone    => { base => { qcow2 => 1, raw => 1 }, current => { qcow2 => 1, raw => 1 } },
        template => { current => { qcow2 => 1, raw => 1 } },
    };
    my ($vtype, $name, $vmid, $basename, $basevmid, $isBase, $format) = $class->parse_volname($volname);
    my $key = $snapname ? 'snap' : ($isBase ? 'base' : 'current');
    return 1 if defined($features->{$feature}->{$key}->{$format});
    return undef;
}

sub status {
    my ($class, $storeid, $scfg, $cache) = @_;
    return undef if !$class->check_mounted($storeid, $scfg, $cache);
    return $class->SUPER::status($storeid, $scfg, $cache);
}

1;
