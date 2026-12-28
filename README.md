<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->

# LeilFS storage plugin for Proxmox VE 9

`libpve-storage-custom-leilfs-perl` adds the storage type `leilfs` to
Proxmox VE 9. A storage of this type is a LeilFS file system that every node
mounts with `leil-mount`.

| | |
|---|---|
| Content | VM disks, container volumes, ISO images, container templates, backups, snippets |
| Disk formats | raw (default), qcow2, vmdk |
| Shared | yes, so guests can be migrated live |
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
- Install this package on **every** node of a cluster. A node without it does
  not know the storage type and drops such storages when it writes the storage
  configuration.

## Installation

    apt install ./libpve-storage-custom-leilfs-perl_0.2.0_all.deb

The Proxmox VE services load the plugin by themselves, guests keep running.
Reload the web interface in the browser.

### Upgrade from 0.1.x (0.1.1 or 0.1.2)

    apt install ./libpve-storage-custom-leilfs-perl_0.2.0_all.deb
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
| `nodes` | all | yes | Nodes that use the storage. |
| `shared` | 1 | yes | The storage has the same contents on all nodes. |
| `disable` | 0 | yes | Do not use the storage. |
| `content` | `images,rootdir` | yes | What the storage may hold. |
| `prune-backups` | | yes | Backup retention. |
| `max-protected-backups` | | yes | Protected backups per guest. |

To change `path` or `lfssubfolder`, remove the storage and add it again. The
files on LeilFS are not touched by that.

A new `lfsmaster`, `lfsport` or `lfsoptions` is used by a node the next time it
mounts the storage: after a reboot, or after the storage was unmounted there.

Other settings of Proxmox VE, such as `format`, `preallocation` or `bwlimit`,
are not accepted for this storage type. If `/etc/pve/storage.cfg` has one in a
`leilfs` section, Proxmox VE ignores that line and logs a warning.

### What the plugin accepts

| Setting | Accepted |
|---|---|
| `path` | An absolute path of names made of letters, digits and `_ . + -`, each starting with a letter, a digit or `_`. No `.`, `..`, `//` or trailing `/`. Not a system directory such as `/etc`, `/usr`, `/run` or `/mnt` itself, and no symbolic link. |
| `lfsmaster` | An IPv4 or IPv6 address, or a host name. Host names can have `_` (`leil_master`, `sfs_master_1.local`). |
| `lfsport` | 1 to 65535. |
| `lfssubfolder` | `/`, or a path of names as for `path`, with or without leading and trailing `/`. It is passed to `leil-mount` with a leading `/` and without a trailing one: `pve`, `/pve` and `pve/` all mean `/pve`. |
| `lfsoptions` | Options of the form `name` or `name=value`, separated by commas: `a=1,b=2`. Names: letters, digits, `_ . -`, starting with a letter. Values: letters, digits and `_ . : / @ % + -`. Also accepted, because 0.1.x accepted it: spaces around the commas (`a=1, b=2`), spaces instead of commas (`a=1 b=2`) and `-o` in front of an option (`-o a=1 -o b=2`). Not accepted: the [refused mount options](#refused-mount-options). |

The web interface and the API refuse other values, when a storage is added and
when it is changed.

A value in `/etc/pve/storage.cfg` that the plugin does not accept, written by
hand or by an earlier version, is never dropped or replaced by a default: the
storage stays in the configuration, and the node does not mount it. The error
names the storage and the setting, for example
`unable to mount storage 'leil1': lfsoptions 'ro,nonempty' is not valid: the mount option 'nonempty' is not allowed`.
If the storage is mounted already, it stays mounted and the log of pvestatd
has the same message once, as a warning. The one exception is an `lfsport`
that is not a number from 1 to 65535: Proxmox VE itself ignores such a line
with a warning, and the default port is used.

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
| `sfsdelayedinit` | It lets `leil-mount` return before it has reached the master, so that a storage looks mounted while it cannot be used. |
| `askpassword` | It makes `leil-mount` ask for a password on a terminal, which it does not have here. |
| `sfscfgfile` | It makes `leil-mount` read more options from a file, which nobody checked and which could hold the options of this table. |

The options of the table that start with `sfs` are also refused under any
other prefix that ends in `fs`, should a client accept them under one.

## How it works

**Mounting.** A node mounts the storage when it first needs it, usually within
seconds after the storage was added, and again after every reboot. The command
is

    leil-mount -H <lfsmaster> -P <lfsport> -S <lfssubfolder> -o <option> ... <path>

with one `-o` for each option of `lfsoptions`. `-H`, `-S` and `-o` are left out
for settings that are not set, `-P` is always passed. `sfsmount` is run with
the same arguments. The command is run as a list of arguments, never through
a shell.

**Its own systemd unit.** `leil-mount` is started in a systemd scope named
after the mount point, for example `pve-leilfs-mnt-pve-leil1.scope`. Without
it, the process that serves the mount would belong to the Proxmox VE service
that happened to mount the storage, and `systemctl restart pvestatd` would end
it, under running guests. On shutdown, systemd stops the scope after the guests
and before the network.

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
| `a file system of type '...' is mounted on '...', which is not a mount of leil-mount` | Something else is mounted on the mount point. If it is a LeilFS mount, see below. |
| `the process of an earlier mount is still running (systemd unit 'pve-leilfs-....scope')` | The file system was unmounted, but its process did not exit within five seconds. Check `systemctl status` of the unit. If no guest uses the old mount anymore, stop the unit; the plugin then mounts again. |
| `directory '...' does not exist or is unreachable` while `findmnt` shows the mount | The process that serves the mount is gone ("Transport endpoint is not connected"). Stop the guests that use it and run `umount <path>`. The plugin mounts the storage again. |
| `mount not removed on node '...'` | The storage was removed while its mount was in use. The timer unmounts it once it is free. |

Useful commands: `pvesm status`, `findmnt <path>`,
`systemctl list-units 'pve-leilfs-*'`,
`journalctl -u pvestatd -u pvedaemon -u pve-leilfs-cleanup`.

## What the plugin assumes about leil-mount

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

## Security notes

- Adding a storage needs the privilege `Datastore.Allocate` on `/storage`. As
  with the NFS and CIFS storages of Proxmox VE, root mounts with the options
  of the storage. Give the privilege only to administrators.
- All values are checked against fixed rules before use, no value can start
  with `-`, and no command line is built as text. A `-o` in `lfsoptions` is
  never passed on: the plugin puts its own `-o` in front of every option.
- Mount options that would change what is mounted, or how the mount is found
  again, are refused.
- `leil-mount` and `sfsmount` are only taken from `/usr/bin` and
  `/usr/local/bin`.

## Files

| File | Purpose |
|---|---|
| `/usr/share/perl5/PVE/Storage/Custom/LeilFSPlugin.pm` | The storage plugin. |
| `/usr/share/pve-manager/js/leilfs-storage.js` | The form of the web interface. |
| `/usr/share/pve-leilfs/webui-hook` | Adds and removes the line in `index.html.tpl`. |
| `/usr/share/pve-leilfs/cleanup-mounts` | Unmounts storages that were removed, run by the timer. |
| `pve-leilfs-cleanup.timer`, `pve-leilfs-cleanup.service` | systemd units for the above. |

## This repository

| Path | Contents |
|---|---|
| `src/PVE/Storage/Custom/LeilFSPlugin.pm` | The storage plugin. |
| `www/leilfs-storage.js` | The form of the web interface. |
| `scripts/` | The helpers that the package installs: `webui-hook`, `cleanup-mounts`. |
| `debian/` | The Debian packaging, with the systemd units and the trigger for `pve-manager`. |
| `docs/` | The user guide, which the package installs with this file. |
| `t/` | The tests that `make check` runs, the browser test of the form (`t/browser/`) and two scripts for a real node (`t/cluster/`). |
| `TESTING.md` | The tests for a real cluster, with the state of each. |
| `LICENSE` | The GNU Affero General Public License, version 3. |

**State of version 0.2.0:** its automated tests pass on the storage API
versions 12 to 17. The tests on a real Proxmox VE cluster with a real LeilFS,
[TESTING.md](TESTING.md), have not been run yet. Until they have, treat the
package as a release candidate.

Releases are built on Debian 13 (trixie) with `make deb`. Every file carries
an SPDX license line and the copyright line of Leil Storage OÜ; keep both in
new files.

Questions and problems: <support@leil.io>, or an issue in this repository.
Do not put passwords or the contents of `/etc/pve/priv` into an issue.

## Building and testing

    make deb             # needs debhelper
    make check           # also run by the package build
    make check-browser   # the form in a headless browser, see t/browser/README.md

`make check` runs four test files. `t/webui-hook.t` runs anywhere.
`t/plugin.t` and `t/api.t` need `libpve-storage-perl` and are skipped without
it. They use stand-ins for `leil-mount`, `systemd-run` and `systemctl`, a
mount table in a file and a storage configuration in memory, so they mount
nothing and leave the configuration of the system alone. `t/webform.js` needs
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
