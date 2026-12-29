<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->

# LeilFS on Proxmox VE: user guide

This guide takes you from a Proxmox VE cluster and a LeilFS to guests that
run from LeilFS, and through the tasks that come up afterwards. It is written
for version 0.2.0 of `libpve-storage-custom-leilfs-perl`.

For every setting and message in detail, see `README.md`. For what has been
tested and what has not, see `TESTING.md`. Both come with the package, in
`/usr/share/doc/libpve-storage-custom-leilfs-perl/`.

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
| LeilFS client | Installed on every node. It provides `leil-mount`, or `sfsmount` in clients before 5.10.0. |
| Access | The LeilFS master must export the folder read-write to the addresses of your nodes. |

Check from every node that the master answers and the client is there:

    nc -zv leil-master.example.com 9421
    command -v leil-mount || command -v sfsmount

If your LeilFS has a standby master, use the address that moves with the
active master, a floating IP address or a DNS name, and not the address of one
machine. A node mounts from one address.

## 2. Install

On **every** node of the cluster:

    apt install ./libpve-storage-custom-leilfs-perl_0.2.0_all.deb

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

    pvesm status --storage leil1          # "active", with total and used space
    findmnt /mnt/pve/leil1                # one line, type fuse
    systemctl status 'pve-leilfs-mnt-pve-leil1.scope'    # the mount process

If the storage stays inactive on a node, the reason is in the log of that
node: `journalctl -u pvestatd -n 20`. [When something is wrong](#8-when-something-is-wrong)
lists the messages.

## 5. First guests on LeilFS

Create a VM or a container as usual and choose `leil1` as the storage for its
disk. Two choices are worth a thought.

**Disk format.** The default is raw. Choose qcow2 if you want snapshots of the
VM; with raw disks, this version has none. Linked clones of a VM template work
with both formats.

| | raw | qcow2 |
|---|---|---|
| Snapshots | no | yes |
| Linked clones of a VM template | yes, the clone is a qcow2 image on top of the raw template | yes |
| Overhead | none | small |

Containers always have raw disks, and a container cannot use a qcow2 image. In
this version they have neither snapshots nor linked clones on LeilFS.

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

**LeilFS properties per folder.** These are set with the `leil` tool of the
LeilFS client, on a node where the storage is mounted. New files take them
over from the folder they are created in, not from the top folder of the
storage.

The plugin creates `dump/`, `images/` and the other folders of a storage when
it activates it, so they exist before you can run these commands. That is why
the goal and the trash time need `-r`. Without it only the top folder changes,
and new disks and backups keep the old goal: you would think that they have
more copies than they do.

| Property | Command | Why you may want it |
|---|---|---|
| Goal (copies or erasure coding) | `leil setgoal -r <goal name> /mnt/pve/leil-backup` | A different protection scheme for backups than for running disks. |
| Trash time | `leil settrashtime -r <seconds> /mnt/pve/leil-vm` | LeilFS keeps deleted files for this time. Until it is over, a removed disk still uses space. |
| Quota | Not with a command on `/mnt/pve/leil-vm`, see [Quota](#quota) | A limit for this cluster. Proxmox VE keeps showing the size of the whole LeilFS. |

Then look at a folder that the plugin made, for example
`leil getgoal /mnt/pve/leil-backup/dump`. It must show the new goal.

Set the properties before the first guests are created. With `-r` the commands
also change every file that exists below the folder, and a new goal makes
LeilFS move the data of all of them. On a storage in use, do that at a quiet
time.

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

<a id="mount-options"></a>
**Mount options.** The Mount Options field takes the options of `leil-mount`,
separated by commas, for example `sfswritecachesize=512,sfsioretries=60`. See
`man leil-mount` for the list. Start without any and add options for a reason.
A few options are refused, because the plugin sets them itself or cannot work
with them; the README lists them.

A password for the master can be given as the option `sfspassword=<password>`,
if it consists of letters, digits and `_ . : / @ % + -` only. Know that it is
then stored in the cluster configuration and visible in the process list of
every node.

## 7. Everyday tasks

### Change what the storage may hold, or which nodes use it

Datacenter > Storage, select the storage, **Edit**. These changes take effect
at once.

![Editing a LeilFS storage](images/edit-form.png)

### Change the master, the port or the mount options

Edit the storage as above, or `pvesm set leil1 --lfsmaster <new address>`.

A node keeps its existing mount, and with it the old master and options,
until it mounts the storage again. To bring one node to the new settings
without a reboot:

1. Migrate or stop the guests of that node that use the storage.
2. `umount /mnt/pve/leil1` on that node.
3. Wait a moment: Proxmox VE mounts it again with the new settings. Check with
   `systemctl status 'pve-leilfs-mnt-pve-leil1.scope'`, which shows the
   arguments of the mount process.

Repeat for each node. Moving the master address under running guests is a
change to plan like any other storage maintenance.

### Upgrade the LeilFS client

A mount that exists keeps running with the old client. After upgrading the
client package on a node, do the three steps above on that node, so that the
storage is mounted by the new client.

### Add a node to the cluster

Install the LeilFS client and this package on the new node, then join it to
the cluster. It mounts the LeilFS storages by itself.

### Take a node out for maintenance

Migrate its guests away and reboot or shut down as usual. On shutdown, the
guests are stopped before LeilFS is unmounted. After the reboot the storage is
mounted again without any action.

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

## 8. When something is wrong

Start with the node where the problem shows:

    pvesm status
    journalctl -u pvestatd -u pvedaemon -n 50
    findmnt /mnt/pve/leil1

| What you see | What it means | What to do |
|---|---|---|
| Storage inactive, log says `leil-mount is not installed on node ...` | The LeilFS client is missing on that node. | Install it. The storage becomes active by itself. |
| Storage inactive, log says `storage 'leil1' is not online` | The node cannot reach the master on its port. | Check the master, the network and firewalls with `nc -zv <master> <port>`. Nothing needs to be done on the nodes when it is back. Guests that run wait for it, but not forever: see [After the master was away](#master-away). |
| Log says `unable to mount storage 'leil1' on ...` followed by text of `leil-mount` | `leil-mount` refused. | The text says why: often the export on the master does not allow this node or this folder. |
| Log says `... is not valid` or `the mount option '...' is not allowed` | A setting of the storage is one the plugin does not accept. | Correct it: Edit in the web interface, or `pvesm set`. |
| `findmnt` shows the mount, but `ls /mnt/pve/leil1` says "Transport endpoint is not connected" | The mount process on this node has died. Guests on this node that had disks open have lost them. | Stop those guests. `umount /mnt/pve/leil1`, or `umount -l` if it says "busy". Proxmox VE mounts the storage again; start the guests. Keep the log of the node for Leil Storage. |
| Log says `the process of an earlier mount is still running` | The storage was unmounted, but its process did not exit. | If no guest uses the old mount anymore: `systemctl stop '<the unit named in the message>'`. |
| A live migration wants to copy the disk | The storage is not marked as shared. | Edit the storage and tick **Shared**. |
| After removing a storage, a node still has it mounted | A guest on that node still uses it. | Stop or move the guest. The node unmounts within about two minutes. |
| The Add dialog does not offer LeilFS | The browser has an old copy of the web interface, or the line that loads the form is missing. | Reload the browser. If that does not help: `/usr/share/pve-leilfs/webui-hook add`. |

When you report a problem to Leil Storage (<support@leil.io>), include the
versions (`pveversion -v | head -3`, `dpkg -S "$(command -v leil-mount || command -v sfsmount)"`),
the section of the storage in `/etc/pve/storage.cfg`, and the log lines above
from the node concerned.

<a id="master-away"></a>
### After the master was away

Guests that run wait for the master, but not forever. With LeilFS 5.13.0 and
the default mount options:

- **A short outage**, such as a restart of the master: guests pause, and go on
  by themselves when it is back.
- **After about three minutes**, reads can fail. The guest then sees disk
  errors, and may make its file system read-only.
- **Writes** wait much longer, by calculation more than an hour. But a disk
  that had a failed write keeps giving errors when the master is back, until
  the guest is stopped and started.

So after an outage of more than two minutes, look at the guests that ran on
the storage: disk errors in their logs, file systems that became read-only.
**Stop and start** those guests, and let them check their file systems. A
reboot from inside the guest is not enough, because the node keeps the disk
open.

These times come from one test machine without Proxmox VE. The disk timeout of
the guest itself can end the wait earlier. Test 14 in TESTING.md measures it on
a cluster. The mount option `sfsioretries` sets how often the client tries
again: with a higher number, guests wait longer.
