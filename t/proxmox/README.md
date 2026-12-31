<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->
# The plugin on Proxmox VE, in containers

    t/proxmox/run

or `make check-proxmox`. This starts a cluster of two Proxmox VE nodes and a LeilFS (one master, three
chunkservers) in containers, installs the package of this tree on the nodes,
adds a storage and runs:

| Command | Tests |
|---|---|
| `run unit` | `make check`, with the Proxmox VE of the node instead of single modules |
| `run suite` | The [storage plugin tests of Proxmox VE](https://pve.proxmox.com/wiki/Storage_Plugin_Test_Suite) that need no running guest: 20 tests |
| `run guest` | The other 7, with a small Debian guest that is built for them. If the only problem is that the guest did not answer within 3 seconds (slow disk), they run once more, and the output says so |
| `run scripts` | `t/cluster/gates.sh` and `t/cluster/smoke.sh` |
| `run scenarios` | 29 tests of the settings and commands of this plugin, of its package, and of failures: a lost chunkserver, a master that is away, a killed node, a shutdown. See `scenarios`. With a part of a name, only those: `run scenarios quota` |

`run up` only starts it, `run shell` opens a shell on the first node, and
`run down` removes everything. `run help` lists the commands. The reports are
in `t/proxmox/results/`.

The nodes are Debian 13 with the packages of Proxmox VE from its public
repository. LeilFS and its client come from the images `leilfs/leil-master`,
`leilfs/leil-chunkserver` and `leilfs/leil-client`. To test another version:
`LEILFS_TAG=<tag> t/proxmox/run`. To test an upgrade from an earlier package:
`LEILFS_TEST_OLD_DEB=<file> t/proxmox/run scenarios upgrade`.

## What it needs

- Docker with Compose, Linux with cgroup v2 or Docker Desktop, 8 GB of memory
  for Docker and 25 GB of disk space.
- **The nodes are privileged containers**: they can change the machine that
  Docker runs on. Use a machine for tests, or Docker Desktop, where this is a
  virtual machine of its own. Do not run it on a node of Proxmox VE.
- Hardware virtualization is optional. Without it the guests are emulated:
  everything still runs, `run guest` takes much longer.
- On a Mac with an Apple chip, switch on "Use Rosetta for x86_64/amd64
  emulation" in Docker Desktop: the images of LeilFS are for amd64. This has
  not been tried yet.

## What it does not show

Containers share one kernel, one clock and one disk. These tests say nothing
about speed, about power loss, or about real networks and drives. They do not
replace the tests on a real cluster in [TESTING.md](../../TESTING.md).

Known differences:

- "volume-chain snapshots" is not tested: the plugin has snapshots of its own.
- "discard (TRIM)" says nothing here, whether it passes or fails. It looks at the
  space used on the whole storage, which also changes for other reasons. LeilFS
  5.13.0 cannot free a part of a file (`fallocate -p` is refused), so discard in
  a guest frees no space.
- On one machine, which has an old layout of cgroups (version 1), Proxmox VE
  could not read the state of a container inside of a container. "container
  rootdir" then fails at "CT is running", for every storage type. The scenario
  "container: snapshot, rollback, clean file system" covers containers there.
