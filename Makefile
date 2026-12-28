# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ

PACKAGE = libpve-storage-custom-leilfs-perl

DESTDIR =
PLUGINDIR = $(DESTDIR)/usr/share/perl5/PVE/Storage/Custom
JSDIR = $(DESTDIR)/usr/share/pve-manager/js
HELPERDIR = $(DESTDIR)/usr/share/pve-leilfs

all:

.PHONY: install
install:
	install -d $(PLUGINDIR) $(JSDIR) $(HELPERDIR)
	install -m 0644 src/PVE/Storage/Custom/LeilFSPlugin.pm $(PLUGINDIR)/
	install -m 0644 www/leilfs-storage.js $(JSDIR)/
	install -m 0755 scripts/webui-hook scripts/cleanup-mounts $(HELPERDIR)/

# t/plugin.t needs the Perl modules of Proxmox VE and t/webform.js needs
# Node.js. Each is skipped where its requirement is missing.
.PHONY: check
check:
	perl t/webui-hook.t
	perl t/plugin.t
	if command -v node >/dev/null; then node t/webform.js; else echo "t/webform.js skipped: no node"; fi

.PHONY: deb
deb:
	dpkg-buildpackage -b -us -uc

.PHONY: clean
clean:
