<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->

# Test list for libpve-storage-custom-leilfs-perl 0.4.0

## Status

| Done | By |
|---|---|
| `make check`: plugin against the Perl modules of Proxmox VE (storage API 12, 13, 15, 16, 17) with stand-ins for `leil-mount`, `sfsmount`, `leil`, `systemd-run` and `systemctl`; the API handlers of Proxmox VE with the configuration in memory; the hook for `index.html.tpl`; the form with stand-ins for Ext JS | automated, in this package |
| `make check-browser`: add and edit form in a headless browser, in the web interface of Proxmox VE 9.0.3 and of the current development version, with a stand-in API | automated, in this package, run during development |
| `make check-proxmox`: Proxmox VE 9.3.1 with LeilFS 5.13.0, a cluster of two nodes in containers on one machine, guests emulated. `make check` on a node; the 27 storage plugin tests of Proxmox VE; `t/cluster/gates.sh` (G1 to G3) and `t/cluster/smoke.sh`; 29 tests of settings, commands, upgrade from 0.2.0 and failures | automated, see `t/proxmox/README.md`. Passed on a machine of GitHub on 31 December 2026: 26 of the 27 plugin tests, and one, "volume-chain snapshots", does not apply |
| G5 to G10 | passed once with LeilFS 5.13.0, on one Linux machine without Proxmox VE, with `qemu-io` or `fio` in place of a guest. Not checked: G6 on a client before 5.10.0 |
| The user guide section "Two servers that stand in for each other": loss of the machine with the master, the steps by hand, a running guest, restore from Proxmox Backup Server 4.2.16, return of the machine; `umount -f -l` with programs that hang | tried once by hand on 29 December 2026, in the containers of `t/proxmox` |
| **Everything below, in virtual machines**: three nodes with Proxmox VE 9.3.1, LeilFS 5.13.0 with one master and six chunkservers | passed on 31 December 2026, see [Result](#result). The three main findings are corrected since then; the parts to repeat are listed there |
| **Real servers and drives** | **open**: test 16, SMR drives, a failover to a second master |

Containers on one machine share a kernel, a clock and a disk. That run says
nothing about speed, power loss, real networks and drives, hardware
virtualization, or a cluster under load. Virtual machines say nothing about
speed and real drives either. Release notes have to say what was not tested on
real servers.

What is new in 0.3 has its own gates, G5 to G10, and its own tests, 17 to 22.
The stand-in for the `leil` tool in the automated tests does what the manual
pages say the tool does. Whether the tool does that is exactly what the gates
check.

## Helpers for the cluster run

| Script | Does | Covers |
|---|---|---|
| `make check-proxmox` | Everything in containers, on a machine with Docker. **Not on a node**, see `t/proxmox/README.md`. Start here: what fails there does not need a cluster to be found. | Parts of tests 2 to 10, 14 and 17 to 22 |
| `t/cluster/gates.sh <master> [<port> [<subfolder>]]` | Mounts by hand on a temporary directory, looks at the mount and its process, unmounts. Proxmox VE is not involved. | G1 to G3, and how long the mount process takes to exit |
| `t/cluster/smoke.sh --yes <master> <subfolder>` | Adds a storage `leilsmoke`, checks mount and scope, tries input that must be refused, ten rounds of unmount and remount, an image, removal. **Changes the storage configuration.** | Parts of tests 1, 2, 5 and 10 |
| `make check-browser` on a node | The form in the web interface of that node's version, against a stand-in API. See `t/browser/README.md`. | The form, not the plugin |

`gates.sh` prints `NOT CHECKED` for what it could not find out, and then ends
with status 3 instead of 0. That is not a pass: do those checks by hand.

Both shell scripts have run on Proxmox VE in containers only. Read them before
the first run on a node.

The storage plugin tests of Proxmox VE can also run on a real node, in a test
cluster: `apt install proxmox-storage-plugin-tests` from its repository
`devel`, then `proxmox-test-runner storage-plugin-validation leil1`. See
<https://pve.proxmox.com/wiki/Storage_Plugin_Test_Suite>.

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
- For G5 and test 18: an export of the master with a password. For test 19:
  two goals that the export allows, here `2` and `ec_4_2`, and a directory
  quota on `/pve`.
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

### Gates for version 0.3

G5 to G10 check what the new functions assume, see "What the plugin assumes
about LeilFS" in README.md. Each belongs to one function: if a gate fails,
that function must not be used until the plugin is corrected, and the others
are not affected. Run them by hand on one node, on a scratch mount
(`/mnt/g5`) or a scratch folder of the file system.

| # | For | Check | Pass |
|---|---|---|---|
| G5 | `password` | With an export that needs a password: `printf 'sfspassword=%s\n' '<password>' > /root/g5.cfg; chmod 600 /root/g5.cfg`, then `leil-mount -H <master> -P 9421 -S /pve -c /root/g5.cfg /mnt/g5`. Then `ps -ef \| grep [l]eil-mount`. Repeat with a wrong password in the file, and with a password that has each of `= ! ? * $ & ( ) [ ] { } < > \| ; : / @ % + - _ . ^ ~`. | Mounts with the right password and not with the wrong one. The options on the command line (`-H`, `-P`, `-S`) still apply. The process list shows the name of the file and not the password. Every character of the list works. If one does not, it has to leave the set that the plugin accepts. |
| G6 | `lfsgoal`, `lfstrashtime`, `lfsquota`, `lfssnapshots` | `ls -l /usr/bin/leil /usr/local/bin/leil`, on a current client and on one before 5.10.0. | On the current client, the tool is at one of the two paths. Note where it is on the older client and what it is called there: the plugin only looks for `leil`, so with another name these four settings need a current client, or the name has to be added to `@LEIL_TOOL_PATHS`. |
| G7 | `lfsgoal`, `lfstrashtime` | In a scratch folder with a file `old`: `leil setgoal ec_4_2 <folder>`, `leil settrashtime 3600 <folder>`, then create a file `new` and a folder `sub` with a file in it. `leil getgoal` and `leil gettrashtime` on all of them. Also: both commands with two folders at once, and `leil setgoal no_such_goal <folder>; echo $?`. | `new`, `sub` and the file in it have the goal and the trash time, `old` has what it had. Two folders at once work. An unknown goal gives an error message and a status that is not 0. |
| G8 | `lfsquota` | Mount the top folder of LeilFS at `/mnt/g8` and `/pve` at `/mnt/g5` (`-S /pve`). `leil setquota -d 0 10737418240 0 0 /mnt/g8/pve`, and other limits on a folder inside `/pve` and on one outside. Write 1 GiB into `/mnt/g5`, then `leil repquota -n -a /mnt/g5`. Also without a quota on `/pve`, and with a quota on the top folder and `leil repquota -n -a /mnt/g8`. **Never `leil setquota -d` on `/mnt/g5`: that limits the whole LeilFS.** | A line that starts with `Directory /mnt/g5/`, then two characters `+` or `-`, then plain numbers of bytes for used, soft limit and hard limit (here about `1073741824 0 10737418240`), then three numbers of inodes. The other folder and the users have lines of their own, the header starts with `#`. Without a quota on `/pve` there is no line for `/mnt/g5/`. For the top folder the path is `/mnt/g8`, without the `/`. |
| G9 | `lfssnapshots` | In a VM with a disk on LeilFS: `fio --name=t --filename=/dev/sdb --rw=randwrite --bs=4k --verify=crc32c --verify_backlog=1000 --time_based --runtime=120`. While it runs, on the node, three times with different names: `qm suspend <vmid>`, `leil makesnapshot <image> <image>.copy`, `qm resume <vmid>`, and time the copy. The pause belongs to the test: Proxmox VE pauses the guest for a snapshot, too. Then `cmp` two of the copies, stop the VM, attach a copy as its disk and run `fio --verify_only` with the same job. On another node: `ls -l` of the copies right after they were made. Then `leil makesnapshot <image> <image>.copy` again. On the same node: `ls` the folder, make a copy, `ls` again at once; then `ls`, make a copy, `mv` it to another name, `ls` at once. | Each copy takes about a second or less whatever the size of the image, and has its size. The copies differ (the image was being written). `fio` reads each copy without a verification error once the VM is stopped and reads from it. This shows that a copy made while the guest is paused is consistent at one moment. A copy made without the pause can have blocks that were written after the command returned: that is known, and no reason to stop here. The other node sees a copy within about a second. An existing target is an error with a status that is not 0, and the reason is printed. `leil dirinfo` of the image shows as `size` what the quota of the folder grows by with each copy. After the `mv`, the listing is right at once. Without it, the copy may be missing for up to a second: this is why the plugin gives each copy a temporary name first. |
| G10 | recovery | On a scratch mount: `kill -9` the process of `leil-mount`, then `stat /mnt/g5; echo $?` and `python3 -c 'import os; os.stat("/mnt/g5")'`. Mount again elsewhere, block the master with a firewall rule, and `stat` again, with `time`. | After the kill: "Transport endpoint is not connected" (`ENOTCONN`, error 107), at once and every time. With the master blocked: `stat` waits or fails with another error, never with that one. The plugin replaces a mount on the first and leaves it alone on the second. |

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
section changed. After steps 1, 4 and 5 the mount is the same one as before
(same PID in the scope). Steps 2 and 3 change what the storage is mounted
with: see test 17 for what the nodes do then.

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

3. The same on a node that also runs a LeilFS master and a chunkserver, with
   the setting of the user guide ("LeilFS servers on a Proxmox VE node") and
   the disks of the chunkserver in `/etc/fstab` with `nofail`. Expected in
   `journalctl -b -1`: the guests stop, then the scope of the storage, then the
   LeilFS servers, then their disks are unmounted. No line has "target is
   busy", and `leil-mount` never reports that it cannot connect to the master.
   After the start, the chunkserver has all its disks.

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

A first try in containers, with the earlier package in a file:
`LEILFS_TEST_OLD_DEB=<file> t/proxmox/run scenarios upgrade`. This has been
done with 0.2.0 only.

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
   (`du` and `leil dirinfo` on the file), for raw and qcow2. With LeilFS 5.13.0
   it does not shrink. That is documented in the user guide, not a failure.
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
   on node1. Expected by design, see also test 21: the VMs on node1 get I/O
   errors and keep getting them. Within about 20 seconds the log of pvestatd
   has "the process of the mount on ... was gone ..., mounting the storage
   again", the storage is active on node1 again, and `findmnt` shows one new
   mount. The VMs that ran have to be stopped and started, and then work. The
   other nodes are not affected. Follow the guide ("Transport endpoint is not
   connected") and confirm that it describes this.
2. **Master outage.** Stop the LeilFS master for one minute, then for ten.
   Expected in both cases: the storage is shown as offline on all nodes, and
   pvestatd keeps reporting the other storages. After one minute, the VMs' I/O
   continues and `fio` verifies. During ten minutes, reads can fail after three
   to six (165 seconds in a test without Proxmox VE, 330 seconds in virtual
   machines), and a disk that had a failed write gives errors until its VM is
   stopped and started. While the master is away, `time pve-leilfs status` and
   `time pvesm status` take less than 15 seconds. For ten minutes after it is
   back, the log of pvestatd has no "status update time" of more than 10
   seconds. Record after how long guests see errors, for reads and for writes, what their file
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
8. **A disk of a chunkserver disappears** on a node that also runs Proxmox VE,
   with the systemd lines of the user guide. Take one data disk away while the
   node runs: pull it, or `echo 1 > /sys/block/<sdX>/device/delete`. Expected:
   the chunkserver goes on with the other disks, and guests notice nothing.
   The disk can still be listed as mounted: `umount -l` its mount point.
   Then restart its service without the disk: it is refused, and the log says
   "asserts failed". Follow the guide to start it without the disk.

### 15. Load for a few hours

Four hours on the cluster of test 1: four VMs with `fio` in a loop with
verification. During that time a live migration of each VM every 15 minutes by
a script, a backup job to `leil1` every hour, and a snapshot and rollback of
one qcow2 VM every hour.

Record at the start and then every hour, and once during a backup: memory of the
mount process on each node (`systemctl status` of the scope), memory of
pvestatd, `findmnt | wc -l`,
the number of `pve-leilfs` units, warnings in the logs. Expected: no steady
growth, no errors, one mount per storage and node throughout.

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

### 17. Version 0.3: a change of the settings

On the cluster of test 1, VM 9001 running on node1 with its disk on `leil1`,
nothing on `leil1` in use on node2 and node3. Note the PID in the scope of
the mount on every node (`systemctl status pve-leilfs-mnt-pve-leil1.scope`).

1. `pvesm set leil1 --lfsoptions <a valid option>`. Expected on all three
   nodes: the same PID as before, also after five minutes. The log says once
   "its settings changed since it was mounted on node ...", and
   `pve-leilfs status leil1` says "mounted with earlier settings" and exits
   with 0. **No node unmounts anything by itself.**
2. `pve-leilfs remount leil1` on node2. Expected: "storage 'leil1' is mounted
   with its current settings", a new PID, the command line of the process has
   the option (`pgrep -af leil-mount`; `findmnt` does not show it), status says
   "mounted with the current settings".
3. The same on node1, where the VM runs: refused with "is in use on node
   'node1' and stays mounted as it is", same PID, the VM never notices.
   Migrate the VM to node2, run it again: now it works.
4. `pvesm set leil1 --lfsmaster <an address that does not answer>` is
   accepted. `pve-leilfs remount leil1` on node3 is refused with "not touching
   the mount ...: the master ... does not answer", same PID. Set the master
   back.
5. Set a wrong password (needs test 18), `pve-leilfs remount` on node3:
   expected "leil-mount failed: ..." and "Storage 'leil1' is NOT mounted on
   node 'node3' now", exit status 1, node1 and node2 unaffected. Set the right
   password: node3 mounts by itself within 20 seconds.
6. In a loop of ten, on node3: `pve-leilfs remount leil1` and, at the same
   moment, `vzdump` of a small guest to `leil1`. Expected: each task either
   works or fails with a clear error and works when repeated. Afterwards
   `umount /mnt/pve/leil1 && ls -A /mnt/pve/leil1` shows nothing (pvestatd
   mounts it again). **If a file is there, report it: it is the reason this is
   a command and not automatic, and it keeps the node from mounting.**
7. Two storages with the same mount point (edit `storage.cfg` by hand):
   `pve-leilfs remount` of either is refused and names the other.

### 18. Version 0.3: the password

Needs G5.

1. Web interface: add `leilpw` for the export with a password, with the
   password in the form. `grep -c password /etc/pve/storage.cfg` is 0.
   `/etc/pve/priv/storage/leilpw.pw` exists on all nodes, mode 0600, with one
   line. The storage is active on all nodes. `ps -ef | grep [l]eil-mount`
   shows `-c /etc/pve/priv/storage/leilpw.pw` and not the password.
   `pvesh get /storage/leilpw` does not have the password.
2. Edit the storage in the form without touching the password, save: the
   file is unchanged (`md5sum` before and after).
3. `pvesm set leilpw --password` with a wrong password: no node unmounts
   anything, and each says once that the storage is mounted with earlier
   settings. `pve-leilfs remount leilpw` on a node without guests on the
   storage: fails with the message of `leil-mount` and "Storage 'leilpw' is
   NOT mounted on node ... now"; the other nodes keep working. Set the right
   password: that node mounts by itself within 20 seconds. No log has either
   password: `journalctl -b | grep -c '<password>'` is 0 on all nodes.
4. `pvesm set leilpw --password 'two words'` and `--password 'a,b'` are
   refused, and the message does not repeat them.
5. `pvesm set leilpw --lfsoptions sfspassword=x` is refused with "the mount
   option 'sfspassword' is not accepted for a storage that is added or
   changed", and so is the same in the form. A storage that has the option
   from 0.2.0 (see test 22, step 5) is still mounted with it, and its node
   logs once where the password belongs, and `pve-leilfs status` says the same.
   `pvesm set <ID> --password` alone is refused. Move it in one step, as the
   message says: `pvesm set <ID> --password --lfsoptions <the other options>`,
   then `pve-leilfs remount <ID>` on a node without guests works. The
   storage is never refused a mount in between. `--lfsoptions
   sfsdonotrememberpassword` is accepted, with and without a password.
6. `pvesm set leilpw --delete password` removes the file. `pvesm remove
   leilpw` of a storage with a password removes it too.

### 19. Version 0.3: goals, trash time and quota

Needs G6, G7 and G8.

1. `pvesm set leil1 --lfsgoal default=2,backup=ec_4_2 --lfstrashtime 3600`.
   Within 20 seconds on each node: no warning in the log, and
   `pve-leilfs status leil1` says "goal and trash time are set".
   `leil getgoal` and `leil gettrashtime` on `/mnt/pve/leil1`, `images`,
   `images/9001`, `dump` and `template/iso`: `2` everywhere but `dump`, which
   has `ec_4_2`, and 3600.
2. A new disk for VM 9001, a disk for a new VM, a backup, an uploaded ISO:
   each has the goal of its directory. The disk that VM 9001 had before still
   has its old goal.
3. `journalctl -u pvestatd --since -10min | grep -c setgoal` and a look at
   the master: the goal was set once per node, not every ten seconds.
4. `pvesm set leil1 --lfsgoal no_such_goal`: accepted (the name is valid), the
   storage stays active, the log of each node says once "goal or trash time
   not set, new files get the ones of LeilFS - leil setgoal failed: ...", and
   `pve-leilfs status` says "not set by this node yet". Set a goal that
   exists: within about a minute the warning is gone from the status.
5. `pvesm set leil1 --lfsquota 1`, with the quotas of G8 (set from a mount of
   the top folder, never on `/mnt/pve/leil1`):
   `pvesm status` and the web interface show 10 GiB as the size of `leil1`
   and the usage of the folder, on all nodes. Remove the quota on LeilFS:
   within about a minute the size is that of the whole file system again,
   without a warning. Fill the folder to its quota: the storage shows as
   full, and a new disk fails with a clear error of LeilFS.
   With `--lfssnapshots 1`, a running VM with two raw disks, and a quota with
   room for a copy of one of them: the snapshot is refused with "the quota of
   the folder has no room for a copy", no `.snap-` file stays, and the VM goes
   on writing to both disks. The same for a linked clone, and for the backup of
   a container in snapshot mode.
6. On a node without the `leil` tool (rename it): `pvesm set leil1 --lfsquota
   1` on that node is refused and names the tool. Set from another node, the
   storage stays active here and the log says once why the quota is not shown.

### 20. Version 0.3: snapshots and clones of raw images

Needs G6 and G9. `pvesm set leil1 --lfssnapshots 1`. This is the part of 0.3
with the most at stake: a snapshot that is not consistent is only found when
it is needed. Do not skip the verification steps.

1. VM 9001, stopped, raw disk on `leil1`: snapshot `s1`. Expected:
   `images/9001/vm-9001-disk-0.raw.snap-s1` exists, made within a second.
   Change data in the VM, snapshot `s2`, change again. Rollback to `s1`: the
   VM has the data of `s1`, and `s2` is still listed and can be rolled back
   to. Remove both: the files are gone.
2. The same with the VM running, with "Include RAM" and without. During the
   snapshot the guest runs `fio` with verification as in G9. Rollback to each
   snapshot: the guest boots (without RAM) or resumes (with RAM), its file
   system check is clean, and `fio --verify_only` passes on the rolled back
   disk. Repeat ten times in a loop. Then repeat the whole step with the cache
   of the disk set to "Write back", and once more without the guest agent in
   the guest: Proxmox VE stops the VM for the moment of a snapshot either way
   (it sends `savevm-start`), and this step checks that what QEMU had not
   written yet is on LeilFS by then.
3. A VM with a raw disk, an EFI disk and a TPM state on `leil1`: snapshot
   while running, rollback, boot.
4. A VM with one raw and one qcow2 disk: snapshot and rollback work, the raw
   disk has a `.snap-` file, the qcow2 disk has its snapshot inside
   (`qemu-img snapshot -l`).
5. Container 9002 with its volume on `leil1`, running, writing in a loop:
   snapshot, rollback, start. Its file system check is clean (`e2fsck -fn` on
   the stopped volume). Ten times. **This checks an assumption with no gate:
   that freezing the file systems of the container is enough for LeilFS to
   see all of its data.** The tests in containers do not show this, because
   they run `sync` in the guest first. This step is required for a release
   without the mark "experimental".
6. Full clone of VM 9001 from snapshot `s1`, with the VM running: the clone
   has the data of `s1`.
7. Convert a VM with raw disks to a template. Linked clone of it: the clone's
   disk is `images/<ID>/vm-<ID>-disk-0.raw`, made within a second, and
   `qemu-img info` shows no backing file. The clone boots and can be written
   to. Remove the template while the clone exists: the clone still works. The
   same for a container template.
8. With `--lfssnapshots 0`: a snapshot of a raw disk is refused with a clear
   message, a linked clone of a raw template is the qcow2 image of Proxmox VE
   again, and the snapshots that exist can still be rolled back to and
   removed.
9. Remove a VM that has snapshots, with "Purge": `images/<ID>` is gone. A
   template cannot be made of a VM with snapshots, and a disk with snapshots
   cannot be moved to another VM.
10. Backup of a VM with snapshots, live migration of a VM with snapshots
    (snapshot on node1, migrate, rollback on node2), `qm rescan`: no
    `.snap-` file is taken for a disk.
11. Usage: note `leil dirinfo` of `images/9001` and the quota before and
    after a snapshot of a 32 GiB disk, and after writing 1 GiB to the disk,
    once in one piece and once as blocks of 4 KiB all over it. Record what a
    snapshot costs in the listing, in the quota and on the chunkservers, and
    how much slower the first writes after it are, for the user guide.
12. Clones and rollbacks right after one another: a linked clone of a template
    with two raw disks, ten times in a loop: all succeed, with the disks
    `disk-0` and `disk-1`. Rollback and start of a VM in one line
    (`qm rollback 9001 s1 && qm start 9001`), ten times, each time after a
    change in the guest: the guest always has the data of `s1`, and still has
    what it wrote after the start when it is stopped and started again. The
    same with the rollback on node1 and the start on node2, at once and two
    seconds later: note whether node2 can still get the old contents.
13. Snapshot of a stopped VM and, in the same line, removal of the VM: no
    `.snap-` or `.copy-` file stays in `images/<ID>`.

### 21. Version 0.3: recovery

Needs G10. Extends test 14, step 1.

1. `kill -9` the process of the mount on a node where nothing uses `leil1`:
   within 20 seconds it is mounted again, with a warning in the log.
2. The same with a VM running on it, as in test 14, step 1. Then start a
   second VM on that node without stopping the first: it starts on the new
   mount. `findmnt /mnt/pve/leil1` shows one mount. The first VM works after
   stop and start. No unit `pve-leilfs-*` is left in the state failed.
3. Kill the new process three times within a minute: the plugin replaces the
   mount once in that minute and again after it, and the node stays usable.
4. Block the master with a firewall rule on node1 for five minutes: the
   storage is offline on node1, **nothing is unmounted or mounted**
   (`journalctl`, same PID in the scope), and it is back by itself afterwards.
5. With HA: the VM of step 2 as an HA resource. Record what the HA manager
   does when its disk gets I/O errors, for the guide.

### 22. Version 0.3: the rest

1. `pve-leilfs status` on every node, for the states of tests 17 to 21:
   mounted, not mounted, earlier settings, dead mount (while pvestatd is
   stopped), master away, disabled, restricted to other nodes. Its lines
   match what is the case, and it exits with 1 exactly when a line is `FAIL`,
   which includes a storage that the node should have mounted and has not.
   `man pve-leilfs` is there.
2. Import: with `import` among the content types, upload an OVA in the web
   interface and import it as a VM with its disks on `leil1`.
3. `pvesm set leil1 --format qcow2`: a new disk without a chosen format is
   qcow2. `--preallocation off`, `--bwlimit migration=10000`,
   `--content-dirs backup=backups`: each does what it does for an NFS storage.
4. Web interface: the form has Password, and with "Advanced" Goal, Trash
   Time, "Size from Quota" and "Snapshots of Raw Images". Each is saved and
   shown again, the password never is. "Remove the password" removes
   `/etc/pve/priv/storage/<ID>.pw`.
5. Upgrade from 0.2.0 with a storage mounted and in use: the package installs
   without a new mount, and `/run/pve-leilfs/leil1` gets a second line within 20
   seconds. The log says once that the storage was mounted without the limit for
   its read cache, and `pve-leilfs status leil1` says it until `pve-leilfs
   remount leil1` or a reboot. A storage with `sfspassword` among its
   options stays mounted and is mounted again after a reboot, with one
   warning.
6. On one node: `leil-mount --help 2>&1 | grep -i -E 'master|port|subfolder|meta|cfgfile|password'`.
   Every option name it lists for these is refused by the plugin (try each
   with `pvesm set leil1 --lfsoptions <name>=x`), also under a prefix other
   than `sfs`. Report a name that is accepted.

### 23. Version 0.4: servers of LeilFS on a node

On a node that runs a chunkserver, or a master, whose disks have `nofail` in
`/etc/fstab`:

1. `pve-leilfs servers` finds every server and all disks of the chunkserver.
   Compare with the list of disks of the chunkserver, also for SMR drives
   (`zonefs:`), where it has to name the mount of the data, too.
2. `pve-leilfs servers --fix`. Expected: no service was restarted
   (`systemctl show -p ActiveEnterTimestamp <service>` before and after).
   `pve-leilfs servers` reports `OK` only.
3. Shut the node down with running guests on the storage. Expected: no "target
   is busy" and no "Failed unmounting" on the console, all disks unmounted.
4. After the start, the chunkserver runs with all disks.
5. Unplug one disk while the node is off, and start it. Expected: the node
   starts, the chunkserver does not, and `pve-leilfs servers` says so and names
   the disk. Follow the user guide to start it without the disk.
6. With Proxmox Backup Server on the node and a datastore on the storage:
   `systemctl show -p Before 'pve-leilfs-mnt-*.scope'` names its two services,
   and test 3 passes as well.
7. If there is a chunkserver with disks from the network (`_netdev` in
   `/etc/fstab`): `pve-leilfs servers --fix` writes nothing for it and names the
   mount. Set the order from the user guide ("Network disks"), reboot, and
   repeat test 3. Expected: the chunkserver runs with all disks after it.

## Result

Version 0.4.0 at commit `20c633c` (G1 to G10 and tests 2 to 8 and 13 at
`3645e58`, with the same plugin), by Sergei Saltanov, 30 and 31 December 2026:
Proxmox VE 9.3.1 on three nodes, LeilFS 5.13.0 with one master and six
chunkservers, everything in virtual machines. The full report:
<https://github.com/leil-io/pve-leilfs/pull/5#issuecomment-8248179983>.

| Test | Result | Notes |
|---|---|---|
| G1 to G10 | passed | |
| 1 Add, web interface | passed | |
| 2 to 8 Add, edit, write, unmount, reboot, migration, backup | passed | |
| 9 Upgrade from 0.1.1, 0.1.2 and 0.2.0 | passed | |
| 10 Removal | passed | |
| 11 Update of pve-manager | passed | |
| 12 Without leil-mount, with sfsmount | passed | client 5.8.0 |
| 13 Remaining Proxmox checks | passed | |
| 14 Failures | passed | step 3 not tested: only one master |
| 15 Load for a few hours | passed | 4 hours: 64 live migrations, 16 backups, 239 verified `fio` runs |
| 16 Performance baseline | **not measured** | needs real drives |
| 17 to 22 | passed | |
| 23 Servers of LeilFS on a node | passed | SMR drives not tested. Shutdown: 293 s without the setting, 17 to 20 s with it |

To repeat, because it was changed after this run:

| What | Test | Result |
|---|---|---|
| The read cache has a limit: memory of `leil-mount` during a backup of a large disk | 8, 15 | |
| `pve-leilfs status` and pvestatd do not wait for a mount that does not answer | 14 step 2 | |
| A master and a chunkserver in one service, and a chunkserver whose list of disks cannot be read | 23 | |

Also changed after this run, and tested in containers, the first with the
package of 0.2.0: a storage that is still mounted from an earlier version says
that it has no limit for its read cache (test 22, step 5), and a password is
refused while one is among the mount options (test 18, step 5).
