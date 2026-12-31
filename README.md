<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->

# LeilFS storage plugin for Proxmox VE 9

`libpve-storage-custom-leilfs-perl` adds the storage type `leilfs` to
Proxmox VE 9. A storage of this type is a LeilFS file system that every node
mounts with `leil-mount`.

| | |
|---|---|
| Content | VM disks, container volumes, ISO images, container templates, backups, snippets, imports |
| Disk formats | raw (default), qcow2, vmdk |
| Shared | yes, so guests can be migrated live |
| Snapshots | qcow2 as in Proxmox VE; raw with [`lfssnapshots`](#snapshots-and-clones-of-raw-images) |
| Proxmox VE | 9.0 and later (storage API versions 12 to 17) |

New to it? Start with the [user guide](docs/USER-GUIDE.md). This file is the
reference. Before a release, run the tests in [TESTING.md](TESTING.md) on a
cluster.

## Requirements

- Proxmox VE 9 on every node.
- The LeilFS client on every node that uses the storage. The plugin takes the
  first of these that exists:
  1. `/usr/bin/leil-mount`
  2. `/usr/local/bin/leil-mount`
  3. `/usr/bin/sfsmount`
  4. `/usr/local/bin/sfsmount`

  `sfsmount` is the name of the program in LeilFS clients before 5.10.0. The
  client is not a dependency of this package, the plugin reports it if none of
  the four is there.
- For goals, trash time, quota and snapshots of raw images, the `leil` tool
  of the client, in `/usr/bin` or `/usr/local/bin`. This needs a client of
  version 5.10.0 or newer. Storages without these settings do not need it.
- Install this package on **every** node of a cluster. A node without it does
  not know the storage type and drops such storages when it writes the storage
  configuration.

## Installation

    apt install ./libpve-storage-custom-leilfs-perl_0.4.0_all.deb

The Proxmox VE services load the plugin by themselves, guests keep running.
Reload the web interface in the browser.

### Upgrade from 0.2.0

Install the package on every node. Nothing else is needed, and storages stay
mounted. What changes for a storage that exists:

- A node warns once when a storage is mounted with other settings than it
  has now, and `pve-leilfs remount <ID>` mounts it again with the current
  ones. Nothing is unmounted by itself for that, as in 0.2.0.
- A storage that is mounted has no [limit of its read
  cache](#limit-of-the-read-cache) yet. The log says so once, and `pve-leilfs
  status` until it is mounted again: `pve-leilfs remount <ID>` on each node
  when no guest on it uses the storage, or a reboot.
- A password among the mount options (`sfspassword`, `sfsmd5pass`) is no
  longer accepted when a storage is added or changed: use the new setting
  `password`, see [Refused mount options](#refused-mount-options) for how to
  move it. A storage that has one keeps working, with a warning, and its
  other settings can still be changed with `pvesm set`. The form checks the
  mount options on every save, so there such a storage can only be saved once
  the password is moved. The setting `password` takes the password itself: a
  storage that only has the hash (`sfsmd5pass`) needs the password to move.
- A mount whose process is gone is replaced by a new one.

### Upgrade from 0.1.x (0.1.1 or 0.1.2)

    apt install ./libpve-storage-custom-leilfs-perl_0.4.0_all.deb
    apt install --reinstall pve-manager

The second command restores the original files of the web interface. The form
for LeilFS storages is added again automatically, see
[Web interface](#web-interface). Existing storages keep their definition and
their mount.

Settings written for 0.1.x stay valid as they are: host names with `_`,
subfolders without a leading `/`, and mount options separated by spaces or
with `-o` in front.

Before the upgrade, look for [refused mount options](#refused-mount-options)
in the `lfsoptions` of your storages. A storage that has one stays mounted
after the upgrade, with a warning in the log of pvestatd, but is not mounted
again, for example after a reboot, until the option is removed:
`pvesm set <ID> --lfsoptions <the other options>`.

## Adding a storage

In the web interface: Datacenter > Storage > Add > LeilFS.

On the command line:

    pvesm add leilfs leil1 --lfsmaster leil-master.example.com --lfssubfolder /pve \
        --content images,rootdir,iso,vztmpl,backup,snippets

This writes a section like this one to `/etc/pve/storage.cfg`:

    leilfs: leil1
            path /mnt/pve/leil1
            lfsmaster leil-master.example.com
            lfssubfolder /pve
            content images,rootdir,iso,vztmpl,backup,snippets
            shared 1

### Settings

| Setting | Default | Can be changed | Meaning |
|---|---|---|---|
| `path` | `/mnt/pve/<ID>` | no | Mount point on every node. |
| `lfsmaster` | default of `leil-mount` | yes | IP address or DNS name of the LeilFS master. |
| `lfsport` | 9421 | yes | TCP port of the master for clients. |
| `lfssubfolder` | root of the file system | no | Folder of the file system to mount. |
| `lfsoptions` | none | yes | Comma-separated options for `leil-mount`, see below. |
| `password` | none | yes | [Password of the master](#password). Never stored in `storage.cfg`. |
| `lfsgoal` | goal of LeilFS | yes | [Goal](#goals-and-trash-time) of new files. |
| `lfstrashtime` | trash time of LeilFS | yes | [Trash time](#goals-and-trash-time) of new files, in seconds. |
| `lfsquota` | 0 | yes | Show the [quota of the folder](#size-from-the-quota) as the size of the storage. |
| `lfssnapshots` | 0 | yes | [Snapshots and linked clones of raw images](#snapshots-and-clones-of-raw-images). |
| `nodes` | all | yes | Nodes that use the storage. |
| `shared` | 1 | yes | The storage has the same contents on all nodes. |
| `disable` | 0 | yes | Do not use the storage. |
| `content` | `images,rootdir` | yes | What the storage may hold: `images`, `rootdir`, `iso`, `vztmpl`, `backup`, `snippets`, `import`. |
| `prune-backups` | | yes | Backup retention. |
| `max-protected-backups` | | yes | Protected backups per guest. |
| `format`, `preallocation`, `bwlimit`, `content-dirs`, `create-base-path`, `create-subdirs`, `mkdir` | | yes | As for the NFS storage type of Proxmox VE, see `man pvesm`. |

To change `path` or `lfssubfolder`, remove the storage and add it again. The
files on LeilFS are not touched by that.

A node uses a new `lfsmaster`, `lfsport`, `lfsoptions` or password the next
time it mounts the storage: after `pve-leilfs remount <ID>` on that node, or
after a reboot. See [A change of the settings](#how-it-works).

In the web interface, the goal, the trash time and the two switches are shown
with "Advanced" checked. The settings of the last row are set with `pvesm`.

### What the plugin accepts

| Setting | Accepted |
|---|---|
| `path` | An absolute path of names made of letters, digits and `_ . + -`, each starting with a letter, a digit or `_`. No `.`, `..`, `//` or trailing `/`. Not a system directory such as `/etc`, `/usr`, `/run` or `/mnt` itself, and no symbolic link. |
| `lfsmaster` | An IPv4 or IPv6 address, or a host name. Host names can have `_` (`leil_master`, `sfs_master_1.local`). |
| `lfsport` | 1 to 65535. |
| `lfssubfolder` | `/`, or a path of names as for `path`, with or without leading and trailing `/`. It is passed to `leil-mount` with a leading `/` and without a trailing one: `pve`, `/pve` and `pve/` all mean `/pve`. |
| `password` | 1 to 256 printable ASCII characters, without spaces and without `,` `#` `"` `'` and `\`. |
| `lfsgoal` | The name of a goal (up to 32 letters, digits and `_`), or a list `default=<goal>,<content type>=<goal>,...` with the content types `images`, `iso`, `vztmpl`, `backup`, `snippets` and `import`. |
| `lfstrashtime` | 0 to 4294967295. |
| `lfsoptions` | Options of the form `name` or `name=value`, separated by commas: `a=1,b=2`. Names: letters, digits, `_ . -`, starting with a letter. Values: letters, digits and `_ . : / @ % + -`. Also accepted, because 0.1.x accepted it: spaces around the commas (`a=1, b=2`), spaces instead of commas (`a=1 b=2`) and `-o` in front of an option (`-o a=1 -o b=2`). Not accepted: the [refused mount options](#refused-mount-options). |

The web interface and the API refuse other values, when a storage is added and
when it is changed.

A value in `/etc/pve/storage.cfg` that the plugin does not accept, written by
hand or by an earlier version, is never dropped or replaced by a default: the
storage stays in the configuration, and the node does not mount it. The error
names the storage and the setting, for example
`unable to mount storage 'leil1': lfsoptions 'ro,nonempty' is not valid: the mount option 'nonempty' is not allowed`.
If the storage is mounted already, it stays mounted and the log of pvestatd
has the same message once, as a warning. The exceptions are the settings that
are numbers or switches (`lfsport`, `lfstrashtime`, `lfsquota`,
`lfssnapshots`): Proxmox VE itself ignores a line with a value they cannot
have, with a warning, and the default is used.

### Limit of the read cache

`leil-mount` can use up to 60 % of the memory of a node for its read cache, for
each storage. When the memory of a node runs out, the kernel can end the
process, and all guests of the node lose their disks. The plugin therefore
mounts with `readcachemaxsizepercentage=10`, unless `lfsoptions` has this
option with another value. `leil-mount` needs about 1 GB on top. A client that
does not have the option gets none, and the log and `pve-leilfs status` say so.

The limit also replaces a value in `/etc/leil/leil-mount.cfg`, because options
on the command line win over that file. To use another one, set it for the
storage: `pvesm set <ID> --lfsoptions readcachemaxsizepercentage=5`, together
with the other options that it has.

### Refused mount options

These options are refused in `lfsoptions`, whatever their case (`nonempty`,
`NonEmpty`, `NONEMPTY`), because `leil-mount` ignores the case of option
names:

| Option | Why |
|---|---|
| `sfsmaster`, `sfsport`, `sfssubfolder`, `sfsmeta` | They change what is mounted. Use `lfsmaster`, `lfsport` and `lfssubfolder`. |
| `fsname`, `subtype` | They change how the mount shows up in the mount table, by which the plugin finds it again. |
| `nonempty` | It allows mounting over a directory that is not empty. |
| `debug`, `sfsdebug` | They keep `leil-mount` from going to the background. |
| `sfscfgfile` | It makes `leil-mount` read more options from a file, which nobody checked. |
| `sfsdelayedinit` | It lets `leil-mount` return before it has reached the master, so that a storage looks mounted while it cannot be used. |
| `askpassword` | It makes `leil-mount` ask for a password on a terminal, which it does not have here. Use `password`. |

Options that are only for lines of `/etc/fstab` are refused as well:
`_netdev`, `auto`, `bg`, `comment`, `defaults`, `fail`, `fg`, `group`,
`noauto`, `nofail`, `nouser`, `owner`, `user`, `users`, and all that start
with `x-`. `leil-mount` does not know them and does not mount with them. The
storage would go offline with the next mount, for example after a reboot. None
of them is needed: Proxmox VE mounts the storage by itself, and a node also
starts when LeilFS is away.

The options of the table that start with `sfs`, and `askpassword`, are also
refused under any other prefix that ends in `fs`, should a client accept them
under one.

The password of the master does not belong into `lfsoptions` either: there
it is in `/etc/pve/storage.cfg` and on the command line of `leil-mount`,
where every user of a node can read it. `sfspassword` and `sfsmd5pass`, also
under another prefix that ends in `fs`, are refused when a storage is added
or changed; use the setting [`password`](#password). A storage that has such
an option from an earlier version is still mounted with it, and its node says
once in the log where the password belongs. Messages of the plugin show `***`
for the value. A storage cannot have both. `sfsdonotrememberpassword` is a
switch and not a password, and is accepted.

To move a password, set it and take the option out in one step. With both, no
node could mount the storage again, so the password alone is refused:

    pvesm set leil1 --password --lfsoptions <the other options>
    pvesm set leil1 --password --delete lfsoptions     # if there are no others

Proxmox VE 9.0 before `libpve-storage-perl` 9.0.16 does not tell the plugin
enough to refuse the password alone. `pve-leilfs status` reports it there.

In the form: type it into Password and remove it from Mount Options before
saving.

### Password

    pvesm set leil1 --password            # asks for it
    pvesm set leil1 --delete password

or the field "Password" of the form. The password is for a LeilFS export that
has one (`password=` in the exports of the master).

Proxmox VE hands the password to the plugin and does not write it to
`/etc/pve/storage.cfg`. The plugin keeps it in
`/etc/pve/priv/storage/<ID>.pw`, where the CIFS and other storage types keep
theirs: on the cluster file system, readable by root only, the same on all
nodes. The file has one line, `sfspassword=<password>`, and `leil-mount` gets
the name of the file with `-c`. The password is therefore not in the process
list. The file is removed with the password and with the storage. If it has
anything but that one line, the plugin does not use it and says so.

With `-c`, `leil-mount` does not read `/etc/leil/leil-mount.cfg`, the file with
the default options of a node. If you have options in that file, they no longer
apply to a storage that gets a password: put them into `lfsoptions`.

In the form, an empty password field leaves the password as it is, and the
box "Remove the password" removes it.

The master lets a client in if any line of its exports allows it. A line
without a password for the same folder, or with `alldirs` for a folder above
it, makes the password useless.

### Goals and trash time

    pvesm set leil1 --lfsgoal ec_4_2
    pvesm set leil1 --lfsgoal default=2,backup=ec_8_2,iso=1
    pvesm set leil1 --lfstrashtime 86400

In LeilFS, a new file takes its goal (how its data is protected: copies or an
erasure coding scheme) and its trash time (how long it is kept after it was
deleted) from the directory it is created in. With these settings, each node
sets them with `leil setgoal` and `leil settrashtime` on

- the mount point,
- the directory of each content type of the storage (`images`, `dump`,
  `template/iso`, ...), with the goal for that content type if `lfsgoal` has
  one, else the default,
- the directories of the guests below `images` that exist, so that their next
  disk gets the goal too.

It does so once after the settings changed and once after every new mount, for
example after a reboot, not on every look at the storage. **A goal or trash time
that you set by hand on one of these directories does not last:** after
`leil setgoal ec_4_2 /mnt/pve/leil1/images/105`, the directory has the goal of
`lfsgoal` again as soon as any node mounts the storage anew. Files keep theirs.
The goals have to exist on the master, and the export has to allow them
(`mingoal`, `maxgoal`, `mintrashtime`, `maxtrashtime`).

What this does not do:

- **Files that exist keep their goal and trash time.** Changing them makes
  LeilFS rewrite their data. Start that yourself when it suits:
  `leil setgoal -r <goal> /mnt/pve/leil1/images`.
- Removing a setting changes nothing on LeilFS: the directories keep what was
  set last.
- If setting them fails, the storage keeps working, new files get what LeilFS
  gives them, and the log of pvestatd says so once. The node tries again after
  a minute. `pve-leilfs status` shows whether they are set.

Trash time matters for free space: a deleted disk or backup frees its space
only when its trash time is over.

### Size from the quota

    pvesm set leil1 --lfsquota 1

Without it, the size and usage of the storage are those of the whole LeilFS,
as `df` shows them, also when the storage is a subfolder. With it, the plugin
reads the quota of the mounted folder (`leil repquota -a`), at most once a
minute, and reports

- the hard limit of the quota as the size,
- what the quota counts as used,
- the rest as free, but no more than the whole file system has free.

If the folder has no hard limit for its size, or the quota cannot be read, the
size of the whole file system is reported, in the second case with a warning
in the log.

**Do not set the quota on the mount point of the storage.** If the storage has
a subfolder, `leil setquota -d ... /mnt/pve/leil1` limits the whole LeilFS
instead of the subfolder (LeilFS 5.13.0), and `leil repquota -d` on the mount
point does not show it. Mount the top folder of LeilFS somewhere else and use
the real path, here for 10 TiB on the subfolder `/pve`:

    mkdir /mnt/leil-root
    leil-mount -H <master> /mnt/leil-root
    leil setquota -d 0 10995116277760 0 0 /mnt/leil-root/pve
    leil repquota -d /mnt/leil-root/pve
    umount /mnt/leil-root

`leil setquota -d 0 0 0 0 <path>` removes a quota, also one that was set on
the mount point by mistake, with the same path.

### Snapshots and clones of raw images

    pvesm set leil1 --lfssnapshots 1

Proxmox VE keeps the snapshots of a qcow2 image inside the image. A raw image
has no room for that, so on a storage of files it has no snapshots. LeilFS can
copy a file without copying its data (`leil makesnapshot`): the copy shares
the data with the original, and each of the two only gets data of its own
where it is written to afterwards. With `lfssnapshots`:

- **Snapshot** of a raw image: such a copy next to the image, named
  `<image>.snap-<snapshot>`, for example
  `images/100/vm-100-disk-0.raw.snap-before_upgrade`.
- **Rollback**: a new copy of the snapshot takes the place of the image. Other
  snapshots stay, also later ones.
- **Removing a snapshot** removes its file.
- **Linked clone** of a template with raw disks: each disk of the clone is
  such a copy of the base image. The clone is a raw image and does not depend
  on the template, which can be removed while clones exist. Without the
  setting, Proxmox VE makes a qcow2 image on top of the base image, which is
  not possible for containers.
- **Full clone from a snapshot** works, too.

For a VM that runs, Proxmox VE stops the VM for the moment in which the
snapshots of its disks are made, and saves its memory first if asked to. For a
container that runs, its file systems are frozen for that moment.

Things to know:

- Removing an image removes its snapshots. An image with snapshots cannot be
  given to another guest or be made a template.
- LeilFS shares the data in pieces of 64 MiB. The first write to a piece after
  a snapshot copies the whole piece, however small the write is. So the first
  writes after a snapshot are slower, and a snapshot of an image with writes
  all over it soon takes as much space as the image. In a test, 32 writes of
  4 KiB, each to another piece, took 2 GiB. Remove snapshots that you do not
  need anymore, and take one before a change rather than on a schedule.
- Another node can see the image from before a rollback for up to a second,
  because `leil-mount` remembers the contents of directories that long (mount
  option `sfsdirentrycacheto`). Do not raise that value in `lfsoptions` for a
  storage with guest disks. On the node of the rollback, the new contents are
  there at once.
- A snapshot counts its full size in listings and quotas of LeilFS, though it
  shares its data. LeilFS refuses every write to a folder that is over its hard
  quota, also to space that a disk has already. So a snapshot, a linked clone,
  or the backup of a container in snapshot mode is refused if the copy would
  bring the folder of the storage over its quota. The size that counts is what
  `leil dirinfo` shows for the disk: the parts that hold data. The plugin only
  sees a quota of the folder of the storage, not one of a folder above it.
- Removing a snapshot, rolling back and reading a snapshot keep working when
  the setting is switched off again. Taking snapshots and cloning this way do
  not.
- qcow2 images are not affected: they keep the snapshots of Proxmox VE.
- This was tried with LeilFS 5.13.0 on one machine, not yet with guests on a
  Proxmox VE cluster. See [TESTING.md](TESTING.md), test 20, before you rely
  on it.

## How it works

**Mounting.** A node mounts the storage when it first needs it, usually within
seconds after the storage was added, and again after every reboot. The command
is

    leil-mount -H <lfsmaster> -P <lfsport> -S <lfssubfolder> -o <option> ... <path>

with one `-o` for each option of `lfsoptions`. `-H`, `-S` and `-o` are left out
for settings that are not set, `-P` is always passed. `sfsmount` is run with
the same arguments. The command is run as a list of arguments, never through
a shell.

With a password, `-c /etc/pve/priv/storage/<ID>.pw` comes before the options.

**Its own systemd unit.** `leil-mount` is started in a systemd scope named
after the mount point, for example `pve-leilfs-mnt-pve-leil1.scope`. Without
it, the process that serves the mount would belong to the Proxmox VE service
that happened to mount the storage, and `systemctl restart pvestatd` would end
it, under running guests. On shutdown, systemd stops the scope after the guests
and before the network. If servers of LeilFS run on the node itself, systemd
has to know that the scope needs them, or it stops them first, under running
guests: `pve-leilfs servers` reports it, and `pve-leilfs servers --fix` sets
the order, see [LeilFS servers on a Proxmox VE node](docs/USER-GUIDE.md#servers-on-nodes)
in the user guide. Proxmox Backup Server, if it runs on the node, is stopped
before the scope, because it keeps files of its datastores open.

After an unmount, the process of `leil-mount` takes a moment to exit, and
systemd does not start a second scope of the same name. A mount right after
an unmount therefore waits up to five seconds for the old scope to go away,
and clears it if it failed. A scope that keeps running is not stopped by the
plugin: after a lazy unmount (`umount -l`) its process still serves the files
that guests have open. The mount fails with a message that names the unit.

**Never twice.** A storage counts as mounted when `/proc/mounts` has a FUSE
mount on its mount point. Only then is `leil-mount` skipped, and a lock per
mount point keeps two processes from mounting at the same time. A mount point
that is a symbolic link is refused, because the mount would show up under
another path and never be found. If a file system of another type is mounted
on the mount point, the plugin reports it and neither mounts over it nor
unmounts it.

**A change of the settings.** A node keeps a mount, and the master, port,
subfolder, options and password it was made with, until the storage is
mounted again on that node. The plugin never takes a working mount away by
itself. Each node remembers what it mounted a storage with, and when that
differs from what the storage has now, it says so once in the log and in
`pve-leilfs status`. To mount with the current settings without a reboot, run
on the node:

    pve-leilfs remount <ID>

The command first checks the settings, the password file, that the master
answers and that no other storage uses the mount point, and does nothing if a
check fails. It unmounts with a plain `umount`, which the kernel refuses while
a file on the mount is open: on a node where guests use the storage, it
reports that and leaves the mount as it is. Migrate or stop those guests
first. From the unmount to the mount it holds the lock that all mounting of
the plugin goes through.

Two things to know before you run it:

- If `leil-mount` does not accept the new settings, for example a wrong
  password, the storage is not mounted on that node afterwards, and the
  command says so. So try a change on one node that runs no guests before the
  others. Once the settings are corrected, the node mounts by itself.
- Between the unmount and the mount, for about a second, the mount point is
  an empty directory on the disk of the node. A task that creates a disk, a
  backup or an upload on the storage in that moment writes to that disk, and
  `leil-mount` does not mount over a directory that is not empty. Run the
  command while no such task runs on the node. If a storage does not come
  back and `ls -A /mnt/pve/<ID>` shows files while `findmnt` shows no mount,
  move them away.

**A mount whose process is gone.** If the process of `leil-mount` dies, the
kernel answers every access to the mount with "Transport endpoint is not
connected", and nothing but a new mount brings the storage back. The plugin
notices it when Proxmox VE cannot reach the directory: it asks the mount
twice, and if both answers are that error, it unmounts the dead mount and
mounts the storage again, with a warning in the log. Guests that had disks on
the dead mount got I/O errors from the moment the process died and keep the
dead files open: **stop and start them.** While they run, `umount` fails, and
the plugin detaches the dead mount with `umount -l`. This is the only place
where it does that: there is no process left that could still write. A mount
that does not answer at all, for example while the master is away, is not
touched. A mount that keeps dying is replaced once a minute at most.

**Online check.** If `lfsmaster` is set, the storage is only used while the
master accepts connections on `lfsport`. A storage whose master is down is
shown as offline, like an NFS storage whose server is down.

**Unmounting on removal.** When a storage is removed, the node that handles
the request unmounts it right away. Proxmox VE does not tell the other nodes
of a cluster, so each node also runs `pve-leilfs-cleanup.timer` every two
minutes. It unmounts the mounts that the plugin made on this node
(`/run/pve-leilfs/<ID>`) and whose storage is gone from the configuration. A
mount that is still in use, for example by a running guest, stays until it is
free. Removing a storage never deletes files on LeilFS.

A storage that is only disabled, or restricted to other nodes, stays mounted
until the next reboot, as with the network file systems of Proxmox VE.

## The command pve-leilfs

    pve-leilfs status            # all LeilFS storages
    pve-leilfs status leil1
    pve-leilfs remount leil1
    pve-leilfs servers           # servers of LeilFS on this node, --fix sets their order

`status` reports what a node knows about its LeilFS storages, and changes
nothing:

    leil1 on node node1:
      OK    the settings are valid
      OK    mount program: /usr/bin/leil-mount
      INFO  a password is set
      OK    the master leil-master.example.com answers on port 9421
      OK    mounted on /mnt/pve/leil1
      OK    the mount answers
      OK    its process runs in the systemd unit pve-leilfs-mnt-pve-leil1.scope
      OK    it is mounted with the current settings

Lines start with `OK`, `INFO`, `WARN` or `FAIL`. The exit status is 1 if a
line is a `FAIL`, which includes a storage that the node should have mounted
and has not. Run it on every node to see a cluster.

`remount` mounts a storage again on the node it is run on, see
[A change of the settings](#how-it-works). `man pve-leilfs` has the details
of both.

## Web interface

The form is the file `/usr/share/pve-manager/js/leilfs-storage.js`. It is
loaded by one line in `/usr/share/pve-manager/index.html.tpl`, right after the
line that loads `pvemanagerlib.js`:

    <script type="text/javascript" src="/pve2/js/leilfs-storage.js?ver=..."></script>

- `pvemanagerlib.js` is not modified.
- An update of pve-manager replaces `index.html.tpl`. A dpkg trigger of this
  package then adds the line again.
- Removing this package deletes the line, and only this line.
  `dpkg --verify pve-manager` reports nothing afterwards.

To check or repair by hand:

    /usr/share/pve-leilfs/webui-hook status
    /usr/share/pve-leilfs/webui-hook add

If the template has no line that loads `pvemanagerlib.js`, the hook leaves it
alone and prints a warning. Recent versions of Proxmox VE 9 (storage API
version 17) then show a form that they generate from the settings of the
plugin; older ones can only manage the storage on the command line.

## Removing the package

Remove the LeilFS storages first (Datacenter > Storage), then

    apt remove libpve-storage-custom-leilfs-perl

Without the package, Proxmox VE does not know the type `leilfs`. It ignores
such sections of `/etc/pve/storage.cfg` with a warning and drops them the next
time it writes the file.

## Troubleshooting

| Message | Meaning |
|---|---|
| `leil-mount is not installed on node '...' (looked for ...)` | Neither `leil-mount` nor `sfsmount` is in `/usr/bin` or `/usr/local/bin`. Install the LeilFS client on that node. |
| `unable to mount storage '...': lfsoptions '...' is not valid: the mount option '...' is not allowed` | The storage has a [refused mount option](#refused-mount-options), usually from an earlier version. Remove it with `pvesm set <ID> --lfsoptions ...`. |
| `unable to mount storage '...': lfsmaster ...`, `lfssubfolder ...` or `lfsoptions ... is not valid` | The setting in `/etc/pve/storage.cfg` is not one the plugin accepts. Correct it. |
| `storage '...' is not online` | The master does not accept connections on `lfsport` from this node. |
| `unable to mount storage '...' on '...': leil-mount failed: ...` | `leil-mount` failed, its message follows. The command itself is not repeated, because a password can be among its options. |
| `unable to mount storage '...' on '...': leil-mount did not finish within 20s` | `leil-mount` neither mounted nor gave up. Usually the master does not answer, or `leil-mount` stays in the foreground. |
| `unable to mount storage '...': the password file '...' has unexpected contents` | The file with the password was changed by hand. Set the password again: `pvesm set <ID> --password`. |
| `the storage has a password, and '...' among its mount options` | Remove `sfspassword` or `sfsmd5pass` from `lfsoptions`, or remove the password. |
| `the storage has '...' among its mount options, and with a password in both places it cannot be mounted` | Only the password was set, and nothing was changed. Take the option out in the same step: `pvesm set <ID> --password --lfsoptions <the other options>`. |
| `lfsoptions: the mount option '...' is not accepted for a storage that is added or changed` | The password of the master is among the mount options. Move it in one step: `pvesm set <ID> --password --lfsoptions <the other options>`. |
| `the password of the master is among its mount options, where every user of a node can read it` | A warning for a storage from an earlier version. It works; move the password as above. |
| `mountpoint ... is not empty` | There are files in the folder on the local disk where the storage gets mounted, for example written while it was not mounted. Move them away: the node mounts by itself. Empty folders for the content (`images`, `dump`, ...) are not in the way, the plugin removes them. |
| `the LeilFS tool 'leil' is not installed on node '...'` | A setting of the storage needs the `leil` tool of the LeilFS client, the message says which. |
| `its settings changed since it was mounted on node '...'` | Master, port, password or mount options were changed. The mount keeps the earlier settings. `pve-leilfs remount <ID>` on that node, when no guest on it uses the storage, or a reboot. |
| `it was mounted on node '...' without the limit for its read cache` | The storage was mounted by a version before 0.4, or by hand. It works, but can take [too much memory](#limit-of-the-read-cache). `pve-leilfs remount <ID>` as above, or a reboot. |
| `storage '...' is in use on node '...' and stays mounted as it is` | `pve-leilfs remount` on a node whose guests use the storage. Migrate or stop them first. |
| `not touching the mount of storage '...': ...` | `pve-leilfs remount` found something wrong before it unmounted, the reason follows. |
| `Storage '...' is NOT mounted on node '...' now` | `pve-leilfs remount` unmounted, and `leil-mount` did not accept the current settings; its message is in the line before. Correct the settings: the node mounts by itself. |
| `the process of the mount on '...' was gone ("Transport endpoint is not connected"), mounting the storage again` | The process of `leil-mount` died and the plugin replaced the mount. Stop and start the guests of this node that had disks on it, and find out why it died: `journalctl -b | grep -i leil`. |
| `goal or trash time not set, new files get the ones of LeilFS - ...` | `leil setgoal` or `leil settrashtime` failed, the reason follows. Usual causes: the goal does not exist on the master, or the export does not allow it. |
| `reporting the size of the whole file system instead of the quota - ...` | `leil repquota` failed or printed something the plugin does not understand, see [assumptions](#what-the-plugin-assumes-about-leilfs). |
| `storage '...' has snapshots of raw images switched off (setting 'lfssnapshots')` | A snapshot of a raw image was asked for. Switch the setting on, or use qcow2. |
| `the quota of the folder has no room for a copy of '...'` | A snapshot, linked clone or container backup in snapshot mode would bring the folder over its hard quota, and guests would get write errors. Remove snapshots or disks, or raise the quota. For the backup, the mode "suspend" works without a copy. |
| `making a copy of '...' without checking the quota of the folder - ...` | A warning: the `leil` tool did not answer or printed something the plugin does not know. The copy is made. Check the quota yourself. |
| `leil makesnapshot failed: ...` | LeilFS could not make the copy for a snapshot, rollback or clone, its reason follows. |
| `a file system of type '...' is mounted on '...', which is not a mount of leil-mount` | Something else is mounted on the mount point. If it is a LeilFS mount, see below. |
| `the process of an earlier mount is still running (systemd unit 'pve-leilfs-....scope')` | The file system was unmounted, but its process did not exit within five seconds. Check `systemctl status` of the unit. If no guest uses the old mount anymore, stop the unit; the plugin then mounts again. |
| `the mount on '...' does not answer` | The master takes connections, but the mount does not answer within two seconds. This is so for some time after the master was away, or when it hangs. The storage comes back by itself, and pvestatd goes on without it until then. |
| `directory '...' does not exist or is unreachable` while `findmnt` shows the mount | The mount answers with an error. `pve-leilfs status` shows which one. |
| `leil-mount does not know the option 'readcachemaxsizepercentage=10'` | The LeilFS client of this node is old, and its read cache has [no limit](#limit-of-the-read-cache). `pve-leilfs status` says so, too. Install a current one, then `pve-leilfs remount <ID>`. |
| `mount not removed on node '...'` | The storage was removed while its mount was in use. The timer unmounts it once it is free. |

Useful commands: `pve-leilfs status`, `pvesm status`, `findmnt <path>`,
`systemctl list-units 'pve-leilfs-*'`,
`journalctl -u pvestatd -u pvedaemon -u pve-leilfs-cleanup`.

## What the plugin assumes about LeilFS

1. `leil-mount` returns once the file system is mounted and leaves a process
   that serves it. If it stayed in the foreground, mounting would fail with a
   timeout after 20 seconds.
2. The mount has the type `fuse` or `fuse.<name>` in `/proc/mounts`. If not,
   activation fails with the "not a mount of leil-mount" message above, and
   `$MOUNT_FSTYPE_RE` in `LeilFSPlugin.pm` has to be adapted.
3. `leil-mount` accepts `-o` more than once.
4. `sfsmount` takes the same arguments as `leil-mount`.
5. `leil-mount` ignores the case of option names, and the
   [refused mount options](#refused-mount-options) do what the table says.

Version 0.3 adds these, from the manual pages of the LeilFS client. Gates G5
to G10 of [TESTING.md](TESTING.md) check them:

6. `leil-mount -c <file>` reads `sfspassword=<password>` from the file, in
   addition to the options on the command line, and the password is then not
   on the command line of the process that stays. The file format takes the
   password to the end of the line; which characters it treats specially is
   not documented, hence the conservative set of characters.
7. The tool is `leil`. Clients before 5.10.0, which have `sfsmount` in place
   of `leil-mount`, may have it under another name, which the plugin does not
   look for: goals, trash time, quota and raw snapshots need a current client.
8. `leil setgoal <goal> <directory>...` and
   `leil settrashtime <seconds> <directory>...` set what new files in these
   directories get, and leave files that exist alone.
9. `leil repquota -n -a <mount point>` prints a line for each quota that the
   mount can see. The one of the mounted folder starts with `Directory` and
   the path of the mount point, with or without a `/` at the end. The numbers
   after the path are plain bytes: used, soft limit, hard limit.
   `leil dirinfo <file>` prints a line `size:` with what the quota counts for
   the file.
10. `leil makesnapshot <file> <new file>` makes a copy that is complete and
    consistent at one moment **if nothing writes to the file while the copy is
    made**, also if the file is open, and fails if the new file exists. A copy
    of a file that is being written can have data that was written after the
    command returned. So the guest has to be stopped or frozen for the copy.
    Proxmox VE does that for its snapshots; do the same if you run the command
    by hand on the disk of a running guest. The copy is made past the mount, so
    a listing on the same node can miss it for a moment. After `link()` or
    `rename()` through the mount, the node knows the file at once.
11. After the process of a mount died, access to the mount point fails with
    "Transport endpoint is not connected" (ENOTCONN), and while the master is
    away it blocks or fails with another error.

## Security notes

- Adding a storage needs the privilege `Datastore.Allocate` on `/storage`. As
  with the NFS and CIFS storages of Proxmox VE, root mounts with the options
  of the storage. Give the privilege only to administrators.
- All values are checked against fixed rules before use, no value can start
  with `-`, and no command line is built as text. A `-o` in `lfsoptions` is
  never passed on: the plugin puts its own `-o` in front of every option.
- Mount options that would change what is mounted, or how the mount is found
  again, are refused.
- `leil-mount`, `sfsmount` and `leil` are only taken from `/usr/bin` and
  `/usr/local/bin`.
- The password is never in `/etc/pve/storage.cfg`, in the answer of the API,
  in a message of the plugin or, with the setting `password`, on a command
  line. It is in `/etc/pve/priv/storage/<ID>.pw`, which root can read on every
  node of the cluster.
- A file of options for `leil-mount` (`sfscfgfile`) is refused, because it
  could carry the options that are refused. The password file is only used if
  it holds the password and nothing else.
- Names of snapshots and goals, and the trash time, are checked like the other
  values, and every path handed to the `leil` tool is absolute.
- The plugin never unmounts a working mount by itself, except when its
  storage is removed. `umount -l` is only used on a mount without a process,
  see [How it works](#how-it-works).

## Files

| File | Purpose |
|---|---|
| `/usr/share/perl5/PVE/Storage/Custom/LeilFSPlugin.pm` | The storage plugin. |
| `/usr/share/perl5/PVE/Storage/Custom/LeilFSPlugin/Servers.pm` | Finds the servers of LeilFS on a node, for `pve-leilfs servers`. |
| `/usr/share/pve-manager/js/leilfs-storage.js` | The form of the web interface. |
| `/usr/share/pve-leilfs/webui-hook` | Adds and removes the line in `index.html.tpl`. |
| `/usr/share/pve-leilfs/cleanup-mounts` | Unmounts storages that were removed, run by the timer. |
| `/usr/sbin/pve-leilfs` | The command for status, remount and servers. |
| `/etc/pve/priv/storage/<ID>.pw` | The password of a storage, if it has one. |
| `/etc/systemd/system/<service>.d/pve-leilfs.conf` | Only after `pve-leilfs servers --fix`: the order for a server of LeilFS. It stays when the package is removed, and does no harm then. |
| `/run/pve-leilfs/<ID>` | What this node mounted the storage with, until the next reboot. |
| `pve-leilfs-cleanup.timer`, `pve-leilfs-cleanup.service` | systemd units for the above. |

## This repository

| Path | Contents |
|---|---|
| `src/PVE/Storage/Custom/` | The storage plugin, and the module behind `pve-leilfs servers`. |
| `www/leilfs-storage.js` | The form of the web interface. |
| `scripts/` | What the package installs besides the plugin: the command `pve-leilfs` and the helpers `webui-hook` and `cleanup-mounts`. |
| `debian/` | The Debian packaging, with the systemd units and the trigger for `pve-manager`. |
| `docs/` | The user guide, which the package installs with this file. |
| `t/` | The tests that `make check` runs, the browser test of the form (`t/browser/`), a Proxmox VE cluster with a LeilFS in containers (`t/proxmox/`) and two scripts for a real node (`t/cluster/`). |
| `TESTING.md` | The tests for a real cluster, with the state of each. |
| `LICENSE` | The GNU Affero General Public License, version 3. |

**State of version 0.4.0:** its automated tests pass on the storage API
versions 12 to 17. On Proxmox VE 9.3.1 with LeilFS 5.13.0, two nodes in
containers on one machine, it passes its own tests in
[t/proxmox](t/proxmox/README.md) and the storage plugin tests of Proxmox VE.
The tests in [TESTING.md](TESTING.md) passed on a cluster of three nodes and six
chunkservers, all in virtual machines. What that run found is corrected; the
corrections are tested in containers only. **It has not run on real servers and
drives yet**: speed, SMR drives and a failover to a second master are not
tested. Until they are, treat `lfssnapshots` as experimental.

Releases are built on Debian 13 (trixie) with `make deb`. Every file carries
an SPDX license line and the copyright line of Leil Storage OÜ; keep both in
new files.

Questions and problems: <support@leil.io>, or an issue in this repository.
Do not put passwords or the contents of `/etc/pve/priv` into an issue.

## Building and testing

    make deb             # needs debhelper
    make check           # also run by the package build
    make check-browser   # the form in a headless browser, see t/browser/README.md
    make check-proxmox   # Proxmox VE and LeilFS in containers, see t/proxmox/README.md

`make check` runs four test files. `t/webui-hook.t` runs anywhere.
`t/plugin.t` and `t/api.t` need `libpve-storage-perl` and are skipped without
it. They use stand-ins for `leil-mount`, `systemd-run` and `systemctl`, a
mount table in a file and a storage configuration in memory, and for the
`leil` tool, so they mount nothing and leave the configuration of the system
alone. `t/webform.js` needs
Node.js and is skipped without it.

`t/cluster/` has two scripts for a node with a real LeilFS, see
[TESTING.md](TESTING.md).

## Sources

The plugin was written against the storage plugin interface of Proxmox VE, see
<https://pve.proxmox.com/wiki/Storage_Plugin_Development>.

## License

Copyright (C) 2026 Leil Storage OÜ

This program is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option) any
later version. See [LICENSE](LICENSE).
