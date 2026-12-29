<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->

# Test list for libpve-storage-custom-leilfs-perl 0.2.0

## Status

| Done | By |
|---|---|
| `make check`: plugin against the Perl modules of Proxmox VE (storage API 12, 13, 15, 16, 17) with stand-ins for `leil-mount`, `sfsmount`, `systemd-run` and `systemctl`; the API handlers of Proxmox VE with the configuration in memory; the hook for `index.html.tpl`; the form with stand-ins for Ext JS | automated, in this package |
| `make check-browser`: add and edit form in a headless browser, in the web interface of Proxmox VE 9.0.3 and of the current development version, with a stand-in API | automated, in this package, run during development |
| `t/cluster/gates.sh`, G1 to G3 | passed once with LeilFS 5.13.0, on a single Linux machine without Proxmox VE. **Open on a node** |
| `t/cluster/smoke.sh` | **never run on a node**, only with stand-ins for the commands of Proxmox VE |
| Package build, install, trigger, removal with dpkg and a dummy pve-manager | once, by hand, during development |
| **Everything below: a Proxmox VE host, a real `leil-mount`, a real LeilFS** | **open** |

The plugin itself has not run on Proxmox VE or mounted a LeilFS yet. Do not
release before the gates and tests below have passed.

## Helpers for the cluster run

| Script | Does | Covers |
|---|---|---|
| `t/cluster/gates.sh <master> [<port> [<subfolder>]]` | Mounts by hand on a temporary directory, looks at the mount and its process, unmounts. Proxmox VE is not involved. | G1 to G3, and how long the mount process takes to exit |
| `t/cluster/smoke.sh --yes <master> <subfolder>` | Adds a storage `leilsmoke`, checks mount and scope, tries input that must be refused, ten rounds of unmount and remount, an image, removal. **Changes the storage configuration.** | Parts of tests 1, 2, 5 and 10 |
| `make check-browser` on a node | The form in the web interface of that node's version, against a stand-in API. See `t/browser/README.md`. | The form, not the plugin |

`gates.sh` prints `NOT CHECKED` for what it could not find out, and then ends
with status 3 instead of 0. That is not a pass: do those checks by hand.

Neither shell script has run on a Proxmox VE node yet. Read them before the
first run and treat a failure of the script itself as a finding about the
script.

## Setup

- A cluster of three Proxmox VE 9 nodes (`node1` to `node3`), fully updated.
  Repeat tests 1 to 8 on Proxmox VE 9.0 if that version is still supported.
- A LeilFS with its master reachable from all nodes, here
  `leil-master.example.com`, port 9421, and a folder `/pve` in it.
- The LeilFS client on all nodes.
- This package on all nodes.
- One Linux VM (ID 9001) with the guest agent and `fio`, one container (9002).
- For test 9: one more node, or a snapshot of one, with version 0.1.1 or
  0.1.2 (best: one of each) and a LeilFS storage that a running VM uses.
- For test 12: a LeilFS client before 5.10.0, which has `sfsmount` and no
  `leil-mount`, on one node or to install there.

In the commands, `leil1` is the storage and `/mnt/pve/leil1` its mount point.

## Gates

These four check what the plugin assumes about `leil-mount` and LeilFS. G1 to
G3 are what versions 0.1.1 and 0.1.2 assume as well; run them anyway. If one
fails, stop and fix the plugin first; the other tests would only repeat the
failure.

| # | Check | Pass |
|---|---|---|
| G1 | On one node, by hand: `mkdir /mnt/g1 && leil-mount -H leil-master.example.com -P 9421 -S /pve /mnt/g1 2>&1 \| cat; echo done` | Prints `done` within a few seconds, and `ls /mnt/g1` shows the folder. A process of `leil-mount` keeps running. (The `\| cat` shows whether that process keeps the output of its parent open. If `done` only appears when the file system is unmounted, the plugin would wait 20 seconds on every mount: report it.) |
| G2 | `findmnt -no FSTYPE /mnt/g1` | `fuse` or `fuse.<name>`. |
| G3 | `umount /mnt/g1`, then mount again with two options, each with its own `-o`, `-o ro -o noexec`. Look at `findmnt -no OPTIONS /mnt/g1`. (Not `nodev` or `nosuid`: they are on without being asked for.) | Mounts, and both options are in effect. Then `umount /mnt/g1 && rmdir /mnt/g1`. |
| G4 | After test 2: a VM disk on `leil1` with the default settings (cache "Default (No cache)", which opens the image with `O_DIRECT`), VM started | The VM boots. If it only starts with another cache mode, document that as a requirement before the release. |

## Tests

Each test lists what to do and what must be true afterwards. Unless a test
says otherwise, also check after each one:

- `findmnt -n /mnt/pve/leil1 | wc -l` prints `1` on every node that uses the
  storage (never `2`: that would be a second mount on top of the first),
- `journalctl -b -u pvestatd -u pvedaemon -p warning` has no new lines about
  `leilfs` or `LeilFSPlugin`.

### 1. Add in the web interface

1. Datacenter > Storage > Add. LeilFS is listed once (under "Network" in the
   newer dialog, in the menu of older versions).
2. Try bad values: Master `a;b`, Port `70000`, Subfolder `/a/../b`, Mount
   Point `relative`, Mount Options `ro;x`, then `ro,,x`, then `ro, NonEmpty`.
   Each field turns red and the form cannot be sent; for `NonEmpty` the
   message names the option. Then try values that must be accepted: Master
   `leil_master`, Mount Options `ro, x`, `ro x` and `-o ro -o x`.
3. Add `leil1`: Master `leil-master.example.com`, Subfolder `/pve`, all six
   content types, everything else empty.

Expected: no error. Within about 10 seconds the storage is online on all
three nodes, with the size of the LeilFS. `/etc/pve/storage.cfg` has the
section with `path /mnt/pve/leil1` and `shared 1`. The storage list shows
"Shared: Yes". `systemctl status pve-leilfs-mnt-pve-leil1.scope` is active on
every node and holds the process of `leil-mount`.

### 2. Add on the command line

    pvesm add leilfs leil2 --lfsmaster leil-master.example.com --lfsport 9421 \
        --lfssubfolder /pve --lfsoptions <one valid option> --content images,backup --nodes node1,node2
    pvesm status

Expected: `leil2` is active on node1 and node2 and not mounted on node3. The
`leil-mount` process on node1 was started with exactly the configured
arguments: `systemctl status 'pve-leilfs-mnt-pve-leil2.scope'`.

Refused, with a clear message and nothing written to `storage.cfg`:

    pvesm add leilfs bad1 --lfsmaster 'a;b'
    pvesm add leilfs bad2 --lfsmaster m --lfsoptions 'a;b'
    pvesm add leilfs bad6 --lfsmaster m --lfsoptions 'ro,,x'
    pvesm add leilfs bad7 --lfsmaster m --lfsoptions '-o ro -x'
    pvesm add leilfs bad8 --lfsmaster m --lfsoptions 'ro,nonempty'
    pvesm add leilfs bad9 --lfsmaster m --lfsoptions 'DEBUG'          # names the option
    pvesm add leilfs bad10 --lfsmaster m --lfsoptions 'SfsMaster=other'
    pvesm add leilfs bad11 --lfsmaster -m
    pvesm add leilfs bad3 --lfsmaster m --lfssubfolder '/a/../b'
    pvesm add leilfs bad4 --lfsmaster m --path /etc/leilfs
    pvesm add leilfs bad5 --lfsmaster m --path '/mnt/x;reboot'
    pvesm add leilfs leil1 --lfsmaster m                    # ID exists

Accepted, and mounted with one `-o` per option and `-S /pve` (look at the
arguments of the process in the scope): the forms of settings of 0.1.x.

    pvesm add leilfs leil4 --lfsmaster <a host name with "_", if you have one> \
        --lfssubfolder pve/ --lfsoptions '-o <option 1> -o <option 2>' --nodes node1
    pvesm add leilfs leil5 --lfsmaster leil-master.example.com --lfssubfolder pve \
        --lfsoptions '<option 1>, <option 2> <option 3>' --nodes node1

Then `pvesm remove` `leil2`, `leil4` and `leil5`.

### 3. Edit

1. Web interface: open `leil1`. ID, Mount Point and Subfolder are shown and
   cannot be edited. Remove one content type, set a node restriction, save,
   open again: the changes are there. Undo them.
2. Set Mount Options to a valid option, save. Empty the field, save.
3. `pvesm set leil1 --lfsport 9421`, then `pvesm set leil1 --delete lfsport`.
4. `pvesm set leil1 --path /mnt/other` and
   `pvesm set leil1 --lfssubfolder /x` are refused. So are
   `pvesm set leil1 --lfsoptions NonEmpty` and
   `pvesm set leil1 --lfsoptions 'a;b'`, and the options of the storage are
   unchanged afterwards.
5. `pvesm set leil1 --disable 1`: shown as disabled, guests on it keep
   running. `pvesm set leil1 --disable 0`: active again.

Expected: every accepted change is in `storage.cfg` and nothing else in the
section changed. The mount is the same one as before (same PID in the scope).

### 4. Write

On `leil1`, from node1:

1. VM 9001: one disk of each format, raw, qcow2 and vmdk
   (`qm set 9001 --scsi1 leil1:4,format=qcow2` and so on). Boot, write and
   verify data on each disk: `fio --name=t --filename=/dev/sdX --rw=randrw --bs=4k --size=1G --direct=1 --verify=crc32c`.
2. Take a snapshot of the VM with RAM, roll back, delete the snapshot.
3. Resize the qcow2 disk by 1G. Move a disk from `local` to `leil1` and back.
4. Clone 9001 to a template and create a linked clone from it.
5. Container 9002 with its root disk on `leil1`: start, write a file, stop.
6. Upload an ISO image, download a container template, and put a snippet into
   `/mnt/pve/leil1/snippets`. All three show up in the content view.
7. `ls /mnt/pve/leil1` on node2 and node3 shows the same files.
8. Delete what was created. The files are gone on all nodes.

Expected: no errors, data verifies, the content view matches the files.

### 5. Unmount

1. On node3, which runs no guest from `leil1`: `umount /mnt/pve/leil1`.
   Expected: mounted again within about 10 seconds, once.
2. Unmount again and immediately run
   `for i in 1 2 3 4 5; do pvesm list leil1 & done; wait`.
   Expected: all five succeed, one mount. No error about the unit
   `pve-leilfs-mnt-pve-leil1.scope` existing: the plugin waits for the scope
   of the old mount to go away. Repeat this step ten times in a loop.
3. `pvesm set leil1 --disable 1`, `umount /mnt/pve/leil1` on node3.
   Expected: stays unmounted. Enable again: mounted again.
4. Stop the LeilFS master, or block its port from node3.
   Expected: the storage is shown as offline on node3, pvestatd does not hang
   (other storages keep their status), no `leil-mount` processes pile up.
   Restore the master: online again without action.
5. With VM 9001 running on node1: `systemctl restart pvestatd pvedaemon` on
   node1. Expected: the VM keeps reading and writing, the scope
   `pve-leilfs-mnt-pve-leil1.scope` and its process are unchanged.

### 6. Reboot

1. VM 9001 and container 9002 on `leil1`, both with "Start at boot".
2. Reboot node1 with `reboot`. Watch the console.

Expected: the guests are stopped before LeilFS goes away (no I/O errors in the
guests' logs, no hang at shutdown). After the reboot the storage is mounted
once, without action, and both guests are running. A file written before the
reboot verifies.

### 7. Live migration

1. VM 9001 on node1 with a disk on `leil1`, running `fio` as in test 4 and a
   `ping` from outside.
2. `qm migrate 9001 node2 --online`, then on to node3, then back to node1.
   Also once from the web interface.
3. Container 9002: `pct migrate 9002 node2 --restart`.

Expected: the task log shows no disk being copied. Each migration completes,
`fio` reports no errors, at most a few pings are lost. The disk files did not
move or change name.

Then `pvesm set leil1 --shared 0` and try an online migration: Proxmox VE now
treats the disk as local, so it asks for `--with-local-disks` or copies the
disk. Set `--shared 1` again. This shows that the flag is what makes the
difference.

### 8. Backup

1. Back up VM 9001 (running, mode snapshot) and container 9002 to `leil1`,
   from the web interface, with zstd.
2. Add a note to a backup and mark it as protected. Try to remove it.
3. Set retention "keep last 2" on the storage, make four backups of 9001.
4. Restore 9001 from a backup to a new ID on node2. Restore 9002.
5. Set `max-protected-backups 1`, try to protect a second backup of 9001 as a
   user without `Datastore.Allocate`.
6. A scheduled backup job to `leil1` for one night.

Expected: backups complete and are listed on all nodes. The protected backup
cannot be removed, the note is kept. Pruning leaves the two newest and the
protected one. The restored guests boot. The second protection is refused.

### 9. Upgrade from 0.1.x (0.1.1 and 0.1.2)

Run this once from 0.1.1 and once from 0.1.2, each on a node with a VM running
from a LeilFS storage. Give the storages settings in the forms that 0.1.x
accepted, in `storage.cfg` before the upgrade:

- storage A: `lfsoptions` with spaces or `-o`, for example
  `-o <option 1> -o <option 2>` or `<option 1>, <option 2>`; `lfssubfolder`
  without a leading `/`; if possible an `lfsmaster` with `_`;
- storage B: an `lfsoptions` that has `nonempty` (or `NonEmpty`) next to
  another option.

Before: save `storage.cfg`, the output of `findmnt /mnt/pve/<ID>` and of
`dpkg --verify pve-manager`.

    apt install ./libpve-storage-custom-leilfs-perl_0.2.0_all.deb
    apt install --reinstall pve-manager

Expected:

- The first command prints the note to run the second one.
- The VM keeps running throughout, and the mounts are the same as before:
  same line in `findmnt`, one line each.
- `pvesm status` shows both storages active. Their sections in `storage.cfg`
  are unchanged, with every setting as it was. `shared 1` is added the next
  time Proxmox VE writes the file.
- The storage list shows the same content types and "Shared: Yes" as before
  the upgrade. (A section without a `content` line gets the default of this
  version, `images,rootdir`.)
- `journalctl -u pvestatd -u pvedaemon` since the upgrade has no line with
  "unable to parse value", "unexpected property" or "Error loading storage
  plugin", and for storage A no line with "is not valid". **If it has, a
  setting of 0.1.x is written in a way that 0.2.0 does not accept: stop and
  report the line.**
- For storage B, the log of pvestatd has one warning that names the storage
  and the option `nonempty` and says that the storage stays mounted but cannot
  be mounted again. One line, not one every few seconds.
- `dpkg --verify pve-manager` lists `index.html.tpl` and nothing else of the
  web interface; in particular not `pvemanagerlib.js`.
- `grep -c leilfs-storage.js /usr/share/pve-manager/index.html.tpl` prints 1.
- After reloading the browser: LeilFS is offered once when adding a storage,
  and storage A opens in the new form with its values and can be saved
  unchanged. Storage B opens with the Mount Options field marked, and can
  only be saved once the refused option is removed.
- Tests 3, 5 (step 1) and 7 pass on storage A. After step 1 of test 5, the
  new mount of storage A has `-S` with a leading `/` and one `-o` per option
  (`systemctl status` of its scope shows the arguments).

Then, on a node without running guests on storage B: `umount` its mount
point. Expected: it is not mounted again, `pvesm status` shows it inactive,
and the log names the storage and the option. No directory or file is created
under the mount point. Remove the option with
`pvesm set <ID> --lfsoptions <the other options>`: mounted again within about
10 seconds.

Note: the mount made by 0.1.x is not in a scope of its own. It gets one with
the next mount, for example after the next reboot.

### 10. Removal

Removing a storage:

1. `leil3` on all nodes, not used by any guest. Remove it in the web
   interface, on node1.
   Expected: unmounted on node1 at once, on node2 and node3 within about two
   minutes (`journalctl -u pve-leilfs-cleanup`). The files on LeilFS are
   still there: mount by hand and look. `/run/pve-leilfs/leil3` is gone on
   every node.
2. `leil3` again, with VM 9001 running from it on node1. Remove the storage.
   Expected: the storage is removed with a warning in the log of pvedaemon,
   the VM keeps running, the mount stays on node1 and goes away on the other
   nodes. Stop the VM: unmounted on node1 within about two minutes.
3. `leil1` and `leil3` are never affected by the removal of the other.

Removing the package, on a node without LeilFS storages:

    apt remove libpve-storage-custom-leilfs-perl

Expected: `grep -c leilfs /usr/share/pve-manager/index.html.tpl` prints 0 and
`dpkg --verify pve-manager` prints nothing: the template is the original
again. `pvemanagerlib.js` was never changed. The web interface works and does
not offer LeilFS. `pve-leilfs-cleanup.timer` is gone. Install the package
again: everything is back.

### 11. Update of pve-manager

    apt install --reinstall pve-manager     # or a real update, if one is available
    /usr/share/pve-leilfs/webui-hook status

Expected: the output of apt has "Processing triggers for
libpve-storage-custom-leilfs-perl" and "added the line". The status is
`present`, `grep -c leilfs-storage.js /usr/share/pve-manager/index.html.tpl`
prints 1, and the line is the one right after the line with
`pvemanagerlib.js`. Running the reinstall a second time gives the same file.
After reloading the browser, the form works as in tests 1 and 3.

### 12. Without leil-mount, and with sfsmount

1. On node3, move `leil-mount` away (and `sfsmount`, if it is there). Add a
   storage for all nodes on node3.
   Expected: refused with "leil-mount is not installed on node 'node3'
   (looked for /usr/bin/leil-mount, /usr/local/bin/leil-mount,
   /usr/bin/sfsmount and /usr/local/bin/sfsmount)", in the web interface and
   on the command line. Nothing is written.
2. Add it on node1 instead.
   Expected: active on node1 and node2. On node3 it is inactive, and the log
   of pvestatd has the same message. Nothing is created under the mount point
   on node3.
3. Put `leil-mount` into `/usr/local/bin` on node3.
   Expected: active on node3 within about 10 seconds.
4. On node3, unmount the storage, remove `leil-mount` again and install a
   LeilFS client before 5.10.0, which has `/usr/bin/sfsmount`.
   Expected: active on node3 within about 10 seconds, mounted by `sfsmount`
   with the same arguments (`systemctl status` of the scope). Tests 4, 5
   (steps 1 and 2) and 7 pass with this node in the cluster.
5. With `sfsmount` in `/usr/bin` and `leil-mount` in `/usr/local/bin`,
   unmount.
   Expected: mounted again by `leil-mount`. The order is `/usr/bin/leil-mount`,
   `/usr/local/bin/leil-mount`, `/usr/bin/sfsmount`, `/usr/local/bin/sfsmount`.

### 13. The remaining checks of the Proxmox VE plugin guide

Proxmox asks plugin authors for these in its storage plugin development
guide, in addition to what tests 1 to 8 cover. All on `leil1`.

1. **Proxmox's storage plugin test suite.** Run it against a `leilfs`
   storage, as its documentation describes. Expected: no failure. Keep its
   report with the results below.
2. **vTPM and EFI.** A VM with OVMF, an EFI disk and a TPM state volume, all
   on `leil1`. Boot, reboot, snapshot (qcow2 EFI disk), live migrate.
3. **Disk bus types.** One disk each as SCSI (VirtIO SCSI single), VirtIO
   Block, SATA and IDE, raw and qcow2. Boot from each, run the `fio` verify of
   test 4 on each.
4. **Discard.** A disk with "Discard" on: write 2 GiB in the guest, delete it,
   `fstrim`. Record whether the space of the image file on LeilFS shrinks
   (`du` and `leil dirinfo` on the file), for raw and qcow2. Not shrinking is
   a finding to document, not a failure.
5. **Offline migration.** A stopped VM and a stopped container to another
   node, and back. Expected: no disk is copied.
6. **Migration under load.** As test 7, with `fio --rw=randwrite` at full
   speed in the guest during the migration, five times in a row.
7. **Purging a disk.** Remove a VM with "Purge". Expected: its files are gone
   from `images/`. Record the free space before and after, and again after the
   trash time of the folder (`leil gettrashtime /mnt/pve/leil1`): LeilFS keeps
   deleted files until then.

### 14. Failures

Each with VM 9001 running `fio` with verification on node1, and a second VM
idle. After each: the state of the VMs, the log of pvestatd, and what was
needed to get back to normal. These define the recovery chapter of the user
guide; record what really happens, also where it differs from the guide.

1. **The mount process dies.** `systemctl kill --signal=KILL 'pve-leilfs-mnt-pve-leil1.scope'`
   on node1. Expected by design: the storage becomes inactive on node1, the
   VMs get I/O errors, nothing is remounted over the dead mount by itself, the
   other nodes are not affected. Then follow the guide ("Transport endpoint is
   not connected") and confirm that it works as written.
2. **Master outage.** Stop the LeilFS master for one minute, then for ten.
   Expected in both cases: the storage is shown as offline on all nodes, and
   pvestatd keeps reporting the other storages. After one minute, the VMs' I/O
   continues and `fio` verifies. During ten minutes, reads can fail after about
   three (165 seconds in a test without Proxmox VE), and a disk that had a
   failed write gives errors until its VM is stopped and started. Record after
   how long guests see errors, for reads and for writes, what their file
   systems do, and that a stop and start is enough.
3. **Master failover**, if the LeilFS has a standby master: fail over under
   load. Same expectations as step 2.
4. **A chunkserver is lost** under load, with a goal that tolerates it.
   Expected: no guest notices.
5. **A node loses the storage network** (not the cluster network): block the
   master and chunkservers with a firewall rule on node1 for five minutes.
   Record what the guests and pvestatd on node1 do, and that the other nodes
   are unaffected.
6. **A node is powered off** with an HA-managed VM on `leil1`. Expected: the
   VM is started on another node after fencing and its disk is intact (the
   guest's file system check is clean). This is also the check that nothing
   but the fenced node can still write to the disk.
7. **`systemctl restart pvestatd pvedaemon pveproxy`** on node1 under load.
   Expected: nothing happens to the mount or the VMs.

### 15. Soak

Three days on the cluster of test 1: four VMs with `fio` in a loop with
verification, a nightly backup job to `leil1`, a live migration of each VM
every hour by a script, a snapshot and rollback of one qcow2 VM daily.

Record daily: memory of the mount process on each node
(`systemctl status` of the scope), memory of pvestatd, `findmnt | wc -l`,
the number of `pve-leilfs` units, warnings in the logs. Expected: no growth,
no errors, one mount per storage and node throughout.

### 16. Performance baseline

Not a pass/fail test: numbers to put into the user guide and to compare later
versions against. In a VM with 4 vCPUs and a 32 GiB disk on `leil1`, VirtIO
SCSI single, IO thread on.

| Disk | Cache | 4k random read IOPS | 4k random write IOPS | 1M sequential read MB/s | 1M sequential write MB/s |
|---|---|---|---|---|---|
| raw | Default (no cache) | | | | |
| raw | Write back | | | | |
| qcow2 | Default (no cache) | | | | |
| qcow2 | Write back | | | | |

`fio --direct=1 --ioengine=libaio --iodepth=32 --runtime=120 --time_based`
with `--rw=randread|randwrite --bs=4k` and `--rw=read|write --bs=1M`. Note
the goal of the folder and the mount options used.

## Result

| Test | Proxmox VE version | Date | Result | Notes |
|---|---|---|---|---|
| G1 to G4 | | | | |
| 1 Add, web interface | | | | |
| 2 Add, command line | | | | |
| 3 Edit | | | | |
| 4 Write | | | | |
| 5 Unmount | | | | |
| 6 Reboot | | | | |
| 7 Live migration | | | | |
| 8 Backup | | | | |
| 9 Upgrade from 0.1.1 | | | | |
| 9 Upgrade from 0.1.2 | | | | |
| 10 Removal | | | | |
| 11 Update of pve-manager | | | | |
| 12 Without leil-mount, with sfsmount | | | | |
| 13 Remaining Proxmox checks | | | | |
| 14 Failures | | | | |
| 15 Soak | | | | |
| 16 Performance baseline | | | | |
