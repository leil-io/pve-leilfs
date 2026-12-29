<!-- SPDX-License-Identifier: AGPL-3.0-or-later -->
<!-- Copyright (C) 2026 Leil Storage OÜ -->

# Browser test of the form

`form.test.js` opens the real web interface of Proxmox VE in a headless
browser, adds and edits LeilFS storages through the form of this tree
(`www/leilfs-storage.js`), and checks what the form accepts, refuses and
sends. `server.js` stands in for pveproxy: it serves the files of the web
interface and an API that answers just enough for the storage dialogs. No
Proxmox VE service is contacted and no storage is touched.

Run it with

    make check-browser

It is not part of `make check`, because it needs more than the other tests:

| Needs | Where from |
|---|---|
| Node.js 18 or later | `apt install nodejs` |
| Playwright with a Chromium | `npm install playwright && npx playwright install chromium` in this directory, or set `NODE_PATH` to an installation |
| The files of the web interface | Installed on every Proxmox VE node. Elsewhere, see below. |

Without Playwright or the files, the test says so and exits successfully.

## Settings

| Environment variable | Default | Meaning |
|---|---|---|
| `LEILFS_TEST_EXTJS` | `/usr/share/javascript/extjs` | Directory with `ext-all.js`, `charts.js`, `theme-crisp/`, `locale/` |
| `LEILFS_TEST_TOOLKIT` | `/usr/share/javascript/proxmox-widget-toolkit` | Directory with `proxmoxlib.js` and `css/` |
| `LEILFS_TEST_MANAGER` | `/usr/share/pve-manager` | Directory with `js/pvemanagerlib.js` and `css/` |
| `LEILFS_TEST_BROWSER` | the Chromium of Playwright | Path of a Chromium or Chrome to use instead |

To test against a version of Proxmox VE other than the installed one, build
the three directories from the sources of that version (`extjs`,
`proxmox-widget-toolkit`, `pve-manager`) and point the variables at them. The
test works with both the menu of Proxmox VE 9.0 and the dialog with steps of
later versions.
