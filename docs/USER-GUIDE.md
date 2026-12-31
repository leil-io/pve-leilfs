<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->

# LeilFS on Proxmox VE: user guide

This guide takes you from a Proxmox VE cluster and a LeilFS to guests that
run from LeilFS, and through the tasks that come up afterwards. It is written
for version 0.4.0 of `libpve-storage-custom-leilfs-perl`.

For every setting and message in detail, see `README.md`. For what has been
tested and what has not, see `TESTING.md`. Both come with the package, in
`/usr/share/doc/libpve-storage-custom-leilfs-perl/`.

**Read this first.** This version has been tested on Proxmox VE 9.3.1 with
LeilFS 5.13.0 in containers on one machine, see `TESTING.md` for the results. It has not yet been run on a cluster of real
servers by Leil Storage. Snapshots of raw images in particular: try them on
guests you can afford to lose before you rely on them.

Contents:

1. [Before you start](#1-before-you-start)
2. [Install](#2-install)
3. [Add your first storage](#3-add-your-first-storage)
4. [Check that it works](#4-check-that-it-works)
5. [First guests on LeilFS](#5-first-guests-on-leilfs)
6. [Planning the layout](#6-planning-the-layout)
7. [Everyday tasks](#7-everyday-tasks)
8. [When something is wrong](#8-when-something-is-wrong)

## 1. Before you start

You need:

| | |
|---|---|
| Proxmox VE | Version 9 on every node. |
| LeilFS | A running LeilFS whose master every node can reach on its client port, 9421 unless you changed it. |
| A folder | A folder in LeilFS for this cluster, for example `/pve`. See [Planning the layout](#6-planning-the-layout) for why not the root. |
| LeilFS client | Installed on every node. It provides `leil-mount`, or `sfsmount` in clients before 5.10.0, and the `leil` tool, which goals, trash time, quota and snapshots of raw images need. These four need a client of version 5.10.0 or newer. |
| Access | The LeilFS master must export the folder read-write to the addresses of your nodes. |

Check from every node that the master answers and the client is there:

    nc -zv leil-master.example.com 9421
    command -v leil-mount || command -v sfsmount

If your LeilFS has a standby master, use the address that moves with the
active master, a floating IP address or a DNS name, and not the address of one
machine. A node mounts from one address. For a setup of two machines, see
[Two servers that stand in for each other](#two-servers).

## 2. Install

On **every** node of the cluster:

    apt install ./libpve-storage-custom-leilfs-perl_0.4.0_all.deb

Running guests are not touched. Then reload the Proxmox VE web interface in
your browser, so that it loads the form for LeilFS.

Do not skip a node. A node without the package does not know the storage type
and removes LeilFS storages from the cluster configuration the next time it
writes it.

Upgrading from 0.1.1 or 0.1.2 needs one more command and one check first, see
the README, "Upgrade from 0.1.x".

## 3. Add your first storage

### In the web interface

Open Datacenter > Storage and click **Add**. Type `leil` into the search
field, or look under "Network", and choose **LeilFS**.

![Choosing LeilFS in the Add Storage dialog](images/add-type.png)

Click **Next** and fill in the form.

![The form for a new LeilFS storage](images/add-form.png)

| Field | What to enter |
|---|---|
| ID | A name for the storage in Proxmox VE, for example `leil1`. It cannot be changed later. |
| Master | The address of the LeilFS master. Left empty, `leil-mount` uses its own default, the host name `sfsmaster`. |
| Port | Only if your master does not use 9421. |
| Subfolder | The folder in LeilFS for this cluster, for example `/pve`. It cannot be changed later. |
| Content | What the storage may hold. "Disk image" is for VM disks, "Container" for container volumes. Add ISO images, container templates, backups and snippets as you need them. |
| Nodes | Leave at "All" unless only some nodes should use the storage. |
| Mount Point | Leave empty: the storage is mounted on `/mnt/pve/<ID>` on every node. It cannot be changed later. |
| Shared | Leave ticked. It tells Proxmox VE that all nodes see the same files, which live migration needs. |
| Mount Options | Leave empty at first. See [Mount options](#mount-options) below. |
| Password | Only if the export on the master has a password. It is stored outside the storage configuration, readable by root only. |

With **Advanced** ticked, at the bottom of the dialog, there are four more:

![The advanced settings](images/add-advanced.png)

| Field | What to enter |
|---|---|
| Goal | How LeilFS protects new files of this storage: the name of a goal, or one per kind of content, such as `default=2,backup=ec_4_2`. See [Planning the layout](#6-planning-the-layout). |
| Trash Time (s) | How long LeilFS keeps deleted files of this storage, in seconds. |
| Size from Quota | Show the quota of the folder as the size of the storage, instead of the size of the whole LeilFS. |
| Snapshots of Raw Images | Allow snapshots and fast clones of raw disks. See [First guests](#5-first-guests-on-leilfs). |

All four can be set later as well.

The second tab, "Backup Retention", is the same as for every storage of
Proxmox VE and only matters if the storage holds backups.

Click **Next**, then **Add**. The dialog in Proxmox VE 9.0 has no steps: fill in
the form and click **Add**.

If the form refuses a value, the field is marked and says why. If the storage
cannot be added, the message says what is missing; the most common one is
that `leil-mount` is not installed on the node your browser is connected to.

### On the command line

The same storage, added on any node:

    pvesm add leilfs leil1 --lfsmaster leil-master.example.com --lfssubfolder /pve \
        --content images,rootdir

## 4. Check that it works

In the web interface, the storage appears under every node within a short
time, with the size and usage of your LeilFS. On a node:

    pve-leilfs status leil1               # what this node knows, line by line
    pvesm status --storage leil1          # "active", with total and used space
    findmnt /mnt/pve/leil1                # one line, type fuse

`pve-leilfs status` comes with this package. Every line should start with `OK`
or `INFO`:

    leil1 on node node1:
      OK    the settings are valid
      OK    mount program: /usr/bin/leil-mount
      INFO  no password is set
      OK    the master leil-master.example.com answers on port 9421
      OK    mounted on /mnt/pve/leil1
      OK    the mount answers
      OK    its process runs in the systemd unit pve-leilfs-mnt-pve-leil1.scope
      OK    it is mounted with the current settings

It reports on the node you run it on, and changes nothing.

If the storage stays inactive on a node, the reason is in the log of that
node: `journalctl -u pvestatd -n 20`. [When something is wrong](#8-when-something-is-wrong)
lists the messages.

## 5. First guests on LeilFS

Create a VM or a container as usual and choose `leil1` as the storage for its
disk. Two choices are worth a thought.

**Disk format and snapshots.** The default format is raw. Whether a raw disk
can have snapshots depends on the setting "Snapshots of Raw Images" of the
storage (`lfssnapshots`):

| | raw, setting off | raw, setting on | qcow2 |
|---|---|---|---|
| Snapshots of VMs | no | yes, made by LeilFS | yes, inside the image |
| Snapshots of containers | no | yes | (containers do not use qcow2) |
| Linked clone of a template | a qcow2 image on top of the template | a raw image, at once, independent of the template | yes |
| Linked clone of a container template | no | yes | |
| Overhead | none | none | small |

With the setting on, a snapshot of a raw disk is a copy that LeilFS makes
without copying the data: it takes about a second whatever the size of the
disk, and uses space only for what changes afterwards. It appears as a file
next to the disk, `vm-100-disk-0.raw.snap-<name>`. You use it like any
snapshot of Proxmox VE: Snapshots tab of the guest, **Take Snapshot**,
**Rollback**, **Remove**.

Four things differ from qcow2 snapshots:

- You can roll back to an older snapshot and keep the later ones.
- A linked clone does not depend on its template. You can remove the template.
- What changes is kept in pieces of 64 MiB. The first write to a piece after
  the snapshot copies all of it, even if the write is small. A guest that
  writes all over its disk, such as a busy database, is slower for a while,
  and its snapshot can soon take as much space as the disk. Take a snapshot
  before a change and remove it afterwards, rather than keeping many.
- LeilFS counts a snapshot with its full size in listings and quotas, though
  it shares its data with the disk. If the folder of the storage has a quota, a
  snapshot that does not fit into it is refused, and so is a linked clone or
  the backup of a container in snapshot mode. Above its quota, LeilFS would
  refuse the writes of your guests. Plan the quota with room for them.

A VM with a TPM has a small disk for its state, which is always raw. It can
only have snapshots with the setting on, also if its other disks are qcow2.

This is new in 0.3. It passed our tests with LeilFS 5.13.0 on a Proxmox VE
cluster of virtual machines, not yet on real servers and drives. Until Leil
Storage has released it as tested, use it where a broken snapshot would cost
you little, and keep backups as you would anyway.

**Cache mode.** Leave the disk's cache setting at its default first. If a VM
does not start, or its disk is slow, with the default, try "Write back" and
tell Leil Storage: how LeilFS behaves with each cache mode is one of the open
checks in TESTING.md.

Then try a live migration of the VM to another node (Migrate, or
`qm migrate <vmid> <node> --online`). The task log must not show a disk being
copied: the disk stays where it is, on LeilFS.

## 6. Planning the layout

**One folder per cluster.** Proxmox VE names disks after the ID of their
guest, `images/100/vm-100-disk-0.raw`. Two clusters that use the same folder
would both own guest 100 and overwrite each other's disks. Give every cluster
its own folder, and never add the same folder to two clusters for guest disks.

**Not the root of the file system.** A folder leaves room for other uses of
the same LeilFS, and lets you set LeilFS properties for it alone, see below.

**One storage or several.** One storage for everything is the simplest.
Separate storages, each with its own subfolder, are worth it when the contents
should be treated differently:

| Storage | Subfolder | Content | Why separate |
|---|---|---|---|
| `leil-vm` | `/pve/vm` | Disk image, Container | Guest disks |
| `leil-backup` | `/pve/backup` | Backup | Its own retention, and LeilFS properties for backups |
| `leil-iso` | `/pve/iso` | ISO image, Container template | Could be shared by several clusters, read-mostly |

<a id="memory"></a>
**Memory of the nodes.** On every node, each LeilFS storage has a process
`leil-mount`, which keeps data that was just read in memory. By itself it can
take 60 % of the memory of the node for that, for example during a backup. If
the memory runs out, the kernel can end the process, and all guests of the node
lose their disks from this storage. So the plugin sets a limit of 10 %.

- Leave memory free on each node, for every LeilFS storage: 10 % of the memory
  of the node, and about 1 GB on top. On test nodes with 8 GB, `leil-mount`
  took up to 1.6 GB with the limit, and 2.5 to 3.1 GB without it.
- To set another limit, for example on nodes with a lot of memory, use the
  mount option `readcachemaxsizepercentage=5`. The number is the percentage.
  In the file `/etc/leil/leil-mount.cfg` of a node, it has no effect.
- A storage that was mounted before you installed version 0.4 gets the limit
  with its next mount: after a reboot, or with `pve-leilfs remount leil1`.
  Until then, `pve-leilfs status` says that it has none.

<a id="servers-on-nodes"></a>
**LeilFS servers on a Proxmox VE node.** The master and the chunkservers can
run on the same machines as Proxmox VE. Then systemd has to be told that the
storage needs them. Otherwise it stops them first when the node shuts down,
while guests still run: guests lose writes, disks of the chunkserver cannot be
unmounted ("target is busy"), and the shutdown can take minutes.

Do this once on every node that runs LeilFS servers:

    pve-leilfs servers          # which servers run here, and is the order right?
    pve-leilfs servers --fix    # set the order for those that need it

The command finds the servers by their programs, so it does not matter what
their services are called. It stops or restarts nothing. The next shutdown
uses the new order. For each service it writes a file such as
`/etc/systemd/system/<service>.d/pve-leilfs.conf`. For a chunkserver, it looks
like this:

    [Unit]
    Wants=remote-fs-pre.target
    Before=remote-fs-pre.target
    WantsMountsFor=/mnt/hdd1 /mnt/hdd2
    AssertPathIsMountPoint=/mnt/hdd1
    AssertPathIsMountPoint=/mnt/hdd2

The master gets only the first two lines, unless it has its own data on a disk
of its own. If you entered the disks of the chunkserver for the master by hand,
take them out again: with them, one missing disk keeps the master from starting,
and the whole storage is down.

The command takes the disks from the list of disks of the chunkserver, and says
if one of them is not mounted. Run it again after you added a disk or took one
out. After the next shutdown, check that no disk was busy:

    journalctl -b -1 | grep -iE 'busy|failed unmounting'

<a id="network-disks"></a>
**Network disks.** Some disks of a chunkserver come over the network, for
example with iSCSI, and have the option `_netdev` in `/etc/fstab`. systemd
mounts them after `remote-fs-pre.target`, so the chunkserver cannot be ordered
before it: systemd would leave out the mount, and the chunkserver would not
start after a reboot. The same is true for a service with
`After=remote-fs.target`; take that line out, if the service does not need it.
Otherwise `pve-leilfs servers --fix` writes nothing for this service and says
why. Order it before the mounts of the storages themselves:

    systemctl list-units --type=scope 'pve-leilfs-*'    # the names of the mounts
    systemctl edit <service>

    [Unit]
    Before=pve-leilfs-mnt-pve-leil1.scope
    WantsMountsFor=/mnt/hdd1 /mnt/san1
    AssertPathIsMountPoint=/mnt/hdd1
    AssertPathIsMountPoint=/mnt/san1

Name the mounts of all LeilFS storages of the node in the line `Before`, and add
new ones. `pve-leilfs servers` checks this setting, too.

If the servers run in containers, the command only reports them. Enter the
lines yourself for the service that runs the containers, with
`systemctl edit docker.service` for example, and name all data disks and
metadata disks. No container of that service then starts while one of these
disks is missing.

The lines with the disks have a second use. They make the chunkserver wait for
its disks when the node starts. Without them, and with disks that have the
option `nofail` in `/etc/fstab`, the chunkserver can start first, find empty
folders, and report the data of those disks as missing. The other side of it:
the guests of the node start after its LeilFS servers, so a dead disk, for which
systemd waits 90 seconds, or a server that starts slowly delays them.

If one of these disks is dead or missing when the chunkserver starts, it does
not start at all, and its log says "asserts failed". That is on purpose: it must
not write into the empty folder where the disk should be. To start it with the
other disks, take the disk out of the list of disks of the chunkserver and out
of both kinds of lines in the file named above, run `systemctl daemon-reload`,
then start the service. `pve-leilfs servers` reports a service that has such a
file and does not run. LeilFS makes the missing copies again from the other
servers, if the goal allows it.

A disk that fails while the chunkserver runs does not stop it: it goes on with
the others. The dead disk stays in the list of mounts, and `pve-leilfs servers`
cannot see that it is dead. Unmount it (`umount -l /mnt/hdd1`) before you
restart the chunkserver. Do not use `RequiresMountsFor` in place of these lines. It would
stop the whole chunkserver together with one disk. `pve-leilfs servers` warns
if a service has it.

`nofail` belongs into the lines of these disks in `/etc/fstab`, if you want the
node to start without them. It does not belong into the settings of the
storage, see [Mount options](#mount-options).

A node that stops takes its LeilFS servers with it. With several nodes, use a
goal that allows the loss of one.

**The order between nodes** is up to you; the setting works within one node
only. While no master runs, the storage does not answer on any node. A node that
shuts down then can hang at "PVE guests", because Proxmox VE sets no time limit
for that step:

- To switch off all nodes, switch off the one with the master last.
- To switch off only the node with the master, make another one the master
  first, see [Two servers that stand in for each other](#two-servers).

**Goal, trash time and quota.** LeilFS decides per folder how files are
protected, how long deleted files are kept, and how much may be stored. New
files take goal and trash time over from the folder they are created in.

| Property | How to set it | Why you may want it |
|---|---|---|
| Goal (copies or erasure coding) | Setting **Goal** of the storage: `pvesm set leil1 --lfsgoal default=2,backup=ec_4_2` | A different protection scheme for backups than for running disks, in one storage. |
| Trash time | Setting **Trash Time**: `pvesm set leil1 --lfstrashtime 86400` | LeilFS keeps deleted files for this time. Until it is over, a removed disk still uses space. |
| Quota | On LeilFS, not with a command on `/mnt/pve/leil1`, see [Quota](#quota). Then **Size from Quota**: `pvesm set leil1 --lfsquota 1` | A limit for this cluster. With the setting, Proxmox VE shows the quota as the size of the storage, so "80 % full" means 80 % of what this cluster may use. |

The goals have to exist on the master, and its export has to allow them for
your nodes. Names of goals are whatever your LeilFS defines; `2` and `ec_4_2`
are examples.

Set goal and trash time before the first guests are created. Each node sets
them on the folders of the storage within seconds. **They apply to files
created afterwards.** Disks, backups and images that exist keep what they
have. To change those too, run for example
`leil setgoal -r ec_4_2 /mnt/pve/leil1/dump` on one node, at a quiet time:
LeilFS then rewrites the data of every file below that folder.

Removing the setting changes nothing on LeilFS: the folders keep their goal.

Do not set another goal by hand on the folder of one guest. After the next
reboot of any node, the folder has the goal of the storage again.

Check with `pve-leilfs status leil1` ("goal and trash time are set") and
`leil getgoal /mnt/pve/leil1/dump`.

<a id="quota"></a>
**Quota.** A quota limits a folder with everything below it.

> **Never set it on the mount point of a storage**, such as `/mnt/pve/leil-vm`.
> If the storage has a subfolder, LeilFS 5.13.0 then limits the whole LeilFS
> instead of the subfolder. Writes of everyone who uses it can fail with "Disk
> quota exceeded", and `leil repquota -d /mnt/pve/leil-vm` does not show why.

Mount the top folder of LeilFS somewhere else, and use the real path of the
subfolder there. For a limit of 10 TiB on `/pve/vm`:

    mkdir /mnt/leil-root
    leil-mount -H <master> /mnt/leil-root
    leil setquota -d 0 10995116277760 0 0 /mnt/leil-root/pve/vm
    leil repquota -d /mnt/leil-root/pve/vm
    umount /mnt/leil-root

The four numbers are the soft and the hard limit in bytes, then the soft and
the hard limit for the number of files; 0 means no limit. `leil repquota` must
show the limit. If LeilFS does not let the node mount its top folder, do this
on a machine that may, for example the master.

On a node, `leil repquota -a /mnt/pve/leil-vm` lists the quota of the storage.
If you set one on the mount point by mistake, take it back with the same path:
`leil setquota -d 0 0 0 0 /mnt/pve/leil-vm`.

With **Size from Quota** on, `pve-leilfs status leil1` shows the quota that the
plugin found.

<a id="mount-options"></a>
**Mount options.** The Mount Options field takes the options of `leil-mount`,
separated by commas, for example `sfswritecachesize=512,sfsioretries=60`. See
`man leil-mount` for the list. Start without any and add options for a reason.
Do not raise `sfsdirentrycacheto` for a storage with guest disks: another node
would then see the result of a rollback later. A few options are refused,
because the plugin sets them itself or cannot work with them; the README lists
them.

Try an option on one node first: `pve-leilfs remount leil1` on a node without
guests. Proxmox VE does not know which options your LeilFS client has. With one
that the client does not know, LeilFS does not mount, and every node would lose
the storage with its next mount, for example after a reboot.

Do not copy a line from `/etc/fstab` into this field. Words such as `nofail`,
`defaults`, `noauto` or `_netdev` are only for that file. LeilFS does not mount
with them, so the plugin refuses them. You do not need them here: Proxmox VE
mounts the storage by itself, and a node also starts when LeilFS is away.

**Password.** If the export on the master has a password, enter it in the
field Password of the form, or run `pvesm set leil1 --password`, which asks
for it. It is kept in `/etc/pve/priv/storage/leil1.pw`, which only root can
read, and is not in the storage configuration or in the process list. It can
have up to 256 characters, without spaces and without `,` `#` `"` `'` `\`.
Do not put the password into the mount options (`sfspassword=...`): there,
every user of a node can read it. A password protects a folder only if no
other line of the exports opens it: `* / rw,alldirs` lets every client into
every folder without one.

For a storage with a password, `leil-mount` does not read the default options of
the node in `/etc/leil/leil-mount.cfg`. If you use that file, enter its options
as mount options of the storage.

<a id="two-servers"></a>
### Two servers that stand in for each other

A small setup can be two machines, each with Proxmox VE, Proxmox Backup Server
and servers of LeilFS: the master and a chunkserver on the first, a shadow
master and a chunkserver on the second, and goal 2. Both then hold all data,
and reads come from the disks of the machine itself. When one machine fails,
the other one can run guests and restore backups, after a few steps by hand.

What follows was tried in containers with LeilFS 5.13.0, Proxmox VE 9.3.1 and
Proxmox Backup Server 4.2.16. Try it with your machines before you need it.

**Set the order of the servers first**, on both machines, with
`pve-leilfs servers --fix`, see
[LeilFS servers on a Proxmox VE node](#servers-on-nodes).

**One cluster, or two installations.** Both work, with different limits:

- Two machines that are not in one cluster count as two clusters. Give each of
  them its own subfolder for guest disks. Moving a guest from one to the other
  (`qm remote-migrate`, or Proxmox Datacenter Manager) copies its disks, even
  though both use the same LeilFS.
- In a cluster, a migration leaves the disks where they are. But a cluster of
  two machines stops working when one of them is off: guests that run keep
  running, and nothing can be started or changed. `pvecm expected 1` on the
  remaining machine lifts that until the other one is back. Use it only when
  the other machine is really off.

**Give the LeilFS master an address of its own**, next to the addresses of the
two machines. Use it in the setting Master of the storages, and as
`MASTER_HOST` of both chunkservers and of the shadow master. Add it by hand on
the machine that has the master:

    ip addr add 192.0.2.10/24 dev vmbr0

Do not write it into the network configuration of a machine. A machine that
comes back after a failure must not take the address again by itself. This
also means: after each start of the machine with the master, add it again.

**When the machine with the master has failed**, on the other one:

1. Make sure that the failed machine is off and stays off.
2. In the configuration of the LeilFS master, for example
   `/etc/leil/leil-master.cfg`, set `PERSONALITY = master`. Then run
   `systemctl reload` for its service.
3. Add the address of the master, with the command above.

The storage becomes active again within about 10 seconds. Nothing has to be
changed in Proxmox VE. For guests that were running, see
[After the master was away](#master-away).

**To switch off the machine with the master on purpose**, move the master first.
Stop the service of the LeilFS master on it and remove the address there
(`ip addr del 192.0.2.10/24 dev vmbr0`). Then do steps 2 and 3 on the other one.

When the machine with the shadow master fails, there is nothing to do.

LeilFS can also move the master and its address by itself. That needs a third
machine, which can be small and only votes. See `man leil-uraft`; it has not
been tried with this plugin.

**When the failed machine is back**, it must not have the address of the
master. Without the address, its LeilFS master disturbs nobody, even if it
still starts as a master. Set `PERSONALITY = shadow` there and run
`systemctl restart` for its service; a reload is not enough in this direction.
Its chunkserver connects by itself. LeilFS makes the missing copies, which
starts after some minutes. Do not switch the roles back before that is done:
`leil-admin chunks-health <master> 9421` must show no file as unsafe or lost.

**Proxmox Backup Server.** Give the backups their own storage or subfolder. A
datastore is a folder below the mount point, for example
`/mnt/pve/leil-backup/pbs`. Only one Backup Server may work with it at a time.
Switch it off on the other one:

    proxmox-backup-manager datastore update <name> --maintenance-mode offline

When the active Backup Server has failed, make the datastore available on the
other one: `proxmox-backup-manager datastore update <name> --delete maintenance-mode`.

The two copies protect against the loss of a machine. They do not protect
against deleted or damaged files, because both copies change together. Keep
another copy of important backups outside of this LeilFS.

## 7. Everyday tasks

### Change what the storage may hold, or which nodes use it

Datacenter > Storage, select the storage, **Edit**. These changes take effect
at once. A node that may no longer use the storage does not offer it anymore,
but keeps it mounted until it reboots, or until you run
`umount /mnt/pve/leil1` there.

![Editing a LeilFS storage](images/edit-form.png)

### Change the master, the port, the password or the mount options

Edit the storage as above, or `pvesm set leil1 --lfsmaster <new address>`.

Nothing happens to the nodes at first: each keeps its mount, with the
settings it was made with, and says so once in its log. `pve-leilfs status
leil1` shows "mounted with earlier settings". You bring the nodes over one by
one:

1. Pick a node that runs no guests from the storage, or migrate its guests
   away.
2. On that node: `pve-leilfs remount leil1`. It checks what it can, unmounts
   and mounts with the new settings. If guests still use the storage there, it
   refuses and changes nothing.
3. Check with `pve-leilfs status leil1`, then migrate guests onto this node
   and repeat on the next one.

Start with one node. If the new settings are wrong, for example a mistyped
password, that node is left without the storage and the command says so,
while all other nodes keep working: correct the settings, and the node mounts
by itself. Run the command while no task creates disks or backups on the
storage on that node.

A reboot of a node has the same effect as step 2.

### Upgrade the LeilFS client

A mount that exists keeps running with the old client. After upgrading the
client package on a node:

1. Migrate or stop the guests of that node that use the storage.
2. `umount /mnt/pve/leil1` on that node.
3. Wait a moment: Proxmox VE mounts it again, with the new client. Check with
   `pve-leilfs status leil1`.

`pve-leilfs remount leil1` does steps 2 and 3 in one go.

### Set or change the password

In the form, the field Password is empty when you edit a storage. Leave it
empty to keep the password, type a new one, or tick "Remove the password". On
the command line:

    pvesm set leil1 --password            # asks for the new password
    pvesm set leil1 --delete password     # the export no longer has one

Nodes use a new password like a new master, see above.

### Add a node to the cluster

Install the LeilFS client and this package on the new node, then join it to
the cluster. It mounts the LeilFS storages by itself.

### Take a node out for maintenance

Migrate its guests away and reboot or shut down as usual. On shutdown, the
guests are stopped before LeilFS is unmounted. After the reboot the storage is
mounted again without any action. If the node also runs servers of LeilFS, it
needs a setting once, and the node with the master needs a plan for the others,
see [LeilFS servers on a Proxmox VE node](#servers-on-nodes).

### Update Proxmox VE

Nothing to do. An update of the `pve-manager` package replaces a file of the
web interface that this package adds one line to; the line is added again
automatically. If the form for LeilFS is ever missing after an update:

    /usr/share/pve-leilfs/webui-hook add

and reload the browser.

### Temporarily stop using a storage

Edit the storage and untick **Enable**. Guests that run from it keep running;
nothing new can be started from it. The mount stays.

### Remove a storage

Move or remove the guests that use it first. Then Datacenter > Storage, select
it, **Remove**. Proxmox VE forgets the storage and every node unmounts it, the
node you are connected to at once and the others within about two minutes.
**The files stay on LeilFS.** To use them again, add a storage with the same
subfolder.

### Free the space of removed disks

LeilFS keeps deleted files in its trash for the trash time of the folder they
were in. If space does not come back after you removed a disk or a backup,
that is why. `leil gettrashtime /mnt/pve/leil1/images` shows the time in
seconds for disks, the same with `/mnt/pve/leil1/dump` for backups.

Deleted snapshots go to the trash too. If you make many, or many backups, they
can fill the disks of LeilFS. Set a shorter **Trash Time** for the storage then.

Space that is freed inside a guest does not come back: LeilFS keeps the size of
a disk after `fstrim` in the guest, also with "Discard" on.

## 8. When something is wrong

Start with the node where the problem shows:

    pve-leilfs status
    journalctl -u pvestatd -u pvedaemon -n 50

A line of `pve-leilfs status` that starts with `FAIL` names the problem, and
`WARN` something to look at.

| What you see | What it means | What to do |
|---|---|---|
| Storage inactive, log says `leil-mount is not installed on node ...` | The LeilFS client is missing on that node. | Install it. The storage becomes active by itself. |
| Storage inactive, log says `storage 'leil1' is not online` | The node cannot reach the master on its port. | Check the master, the network and firewalls with `nc -zv <master> <port>`. Nothing needs to be done on the nodes when it is back. Guests that run wait for it, but not forever: see [After the master was away](#master-away). |
| Log says `unable to mount storage 'leil1' on ...` followed by text of `leil-mount` | `leil-mount` refused. | The text says why: often the export on the master does not allow this node or this folder. |
| Log says `mountpoint /mnt/pve/leil1 is not empty` | Something wrote files into this folder on the local disk while the storage was not mounted. | Look with `ls -R /mnt/pve/leil1` while `findmnt /mnt/pve/leil1` shows nothing, and move the files away. The storage is mounted within about 10 seconds. |
| Log says `... is not valid` or `the mount option '...' is not allowed` | A setting of the storage is one the plugin does not accept. | Correct it: Edit in the web interface, or `pvesm set`. |
| Storage inactive after a reboot, log says `'nofail' is an option for /etc/fstab` (or another word) | An earlier version of the plugin accepted the word. LeilFS does not mount with it. | Take it out: `pvesm set leil1 --delete lfsoptions`, or with `--lfsoptions <the other options>` if there are more. The storage is mounted within about 10 seconds. |
| Guests on one node report I/O errors, and the log says `the process of the mount on ... was gone ("Transport endpoint is not connected"), mounting the storage again` | The mount process on this node died. The plugin has mounted the storage again, but guests that were running still hold the dead files. Containers too: they are shown as running, without their disks. | Stop and start those guests (a reboot from inside the guest is not enough). Check the log for `Out of memory`: see [Memory of the nodes](#memory). New guests can start right away. Keep the log of the node for Leil Storage: `journalctl -b > node.log`. |
| Log says `its settings changed since it was mounted on node ...` | You changed master, port, password or mount options. The node keeps its mount with the earlier settings. | Nothing is wrong. When it suits: migrate the guests away and run `pve-leilfs remount leil1` on that node. |
| Log says `it was mounted on node ... without the limit for its read cache` | You installed version 0.4, which limits the [memory](#memory) of the mount, and the storage is still mounted from before. | The storage works. Soon: migrate the guests away and run `pve-leilfs remount leil1` on that node, or reboot it. |
| A change is refused with `the mount option 'sfspassword' is not accepted`, or `the storage has 'sfspassword' among its mount options` | The storage has the password of the master among its mount options, from an earlier version. | Enter the password in the field Password and remove it from Mount Options, both before you save. On the command line: `pvesm set leil1 --password --lfsoptions <the other options>`. |
| Log says `goal or trash time not set, new files get the ones of LeilFS` | LeilFS refused the goal or the trash time. The storage works, with the protection LeilFS gives by default. | The message ends with the reason. Usually the goal does not exist on the master, or the export does not allow it. Correct the goal; the node tries again within a minute. |
| The storage shows the size of the whole LeilFS though "Size from Quota" is on | The folder has no quota, or the node could not read it. | `pve-leilfs status leil1` says which. How to set one: [Quota](#quota). |
| Taking a snapshot says `has snapshots of raw images switched off` | The guest has a raw disk and the storage does not have "Snapshots of Raw Images" on. | Switch it on, or use qcow2 disks for guests that need snapshots. |
| A snapshot, a clone or a container backup says `the quota of the folder has no room for a copy` | The copy counts with its full size, and the folder would be over its quota. Your guests could not write anymore. | Remove old snapshots, or raise the quota. For the backup of a container, choose the mode "Suspend". |
| Log says `the LeilFS tool 'leil' is not installed on node ...` | A setting of the storage needs the `leil` tool of the LeilFS client. | Install a current LeilFS client on that node. |
| Storage inactive, log says `the mount on ... does not answer` | The master takes connections, but does not answer yet, for example shortly after it was started. | Usually it is over within a minute. If not, look at the master. |
| Log says `unable to mount storage ...` with `error in fuse_session_new` | One of the mount options is not known to the LeilFS client of this node. | Take out the option you added last: `pvesm set leil1 --lfsoptions <the other options>`, or `--delete lfsoptions`. |
| Log says `leil-mount does not know the option 'readcachemaxsizepercentage=10'` | The LeilFS client is old. The storage works, but the memory of its process has no limit. | Install a current LeilFS client, then `pve-leilfs remount leil1`. See [Memory of the nodes](#memory). |
| Commands such as `ls` or `df` hang, and cannot be ended | The master is away, or the node cannot reach it. Programs wait until it answers. | They continue when it is back. If it stays away, stop the guests that use the storage, then run `umount -f -l /mnt/pve/leil1`. This ends the waiting programs with an error. The node mounts the storage again when the master answers. |
| Log says `the process of an earlier mount is still running` | The storage was unmounted, but its process did not exit. | If no guest uses the old mount anymore: `systemctl stop '<the unit named in the message>'`. |
| On shutdown, the console says `target is busy` or `Failed unmounting` for a disk of a chunkserver, or the shutdown hangs | Servers of LeilFS run on this node and are stopped before the guests. | `pve-leilfs servers --fix`, see [LeilFS servers on a Proxmox VE node](#servers-on-nodes). |
| A live migration wants to copy the disk | The storage is not marked as shared. | Edit the storage and tick **Shared**. |
| After removing a storage, a node still has it mounted | A guest on that node still uses it. | Stop or move the guest. The node unmounts within about two minutes. |
| The Add dialog does not offer LeilFS | The browser has an old copy of the web interface, or the line that loads the form is missing. | Reload the browser. If that does not help: `/usr/share/pve-leilfs/webui-hook add`. |

When you report a problem to Leil Storage (<support@leil.io>), include the
versions (`pveversion -v | head -3`, `dpkg -S "$(command -v leil-mount || command -v sfsmount)"`),
the section of the storage in `/etc/pve/storage.cfg`, the output of
`pve-leilfs status` and the log lines above from the node concerned. Look at the
section of the storage before you send it: if it has `sfspassword=` or
`sfsmd5pass=` among its options, from an earlier version, replace the value. The
other parts do not contain the password.

<a id="master-away"></a>
### After the master was away

Guests that run wait for the master, but not forever. With LeilFS 5.13.0 and
the default mount options:

- **A short outage**, such as a restart of the master: guests pause, and go on
  by themselves when it is back.
- **After three to six minutes**, reads can fail. The guest then sees disk
  errors, and may make its file system read-only.
- **Writes** wait much longer, by calculation more than an hour. But a disk
  that had a failed write keeps giving errors when the master is back, until
  the guest is stopped and started.

So after an outage of more than two minutes, look at the guests that ran on
the storage: disk errors in their logs, file systems that became read-only.
**Stop and start** those guests, and let them check their file systems. A
reboot from inside the guest is not enough, because the node keeps the disk
open.

These times come from two tests: the first read failed after 165 seconds on one
machine without Proxmox VE, and after 330 seconds on a cluster of virtual
machines. The disk timeout of the guest itself can end the wait earlier. The
mount option `sfsioretries` sets how often the client tries again: with a higher
number, guests wait longer.
