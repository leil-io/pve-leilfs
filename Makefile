# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ

PACKAGE = libpve-storage-custom-leilfs-perl

DESTDIR =
PLUGINDIR = $(DESTDIR)/usr/share/perl5/PVE/Storage/Custom
JSDIR = $(DESTDIR)/usr/share/pve-manager/js
HELPERDIR = $(DESTDIR)/usr/share/pve-leilfs
SBINDIR = $(DESTDIR)/usr/sbin
MAN8DIR = $(DESTDIR)/usr/share/man/man8

VERSION := $(shell sed -n '1s/^[^(]*(\([^)]*\)).*/\1/p' debian/changelog)

all: pve-leilfs.8

pve-leilfs.8: scripts/pve-leilfs debian/changelog
	pod2man --utf8 --section=8 --name=PVE-LEILFS --center="LeilFS storage plugin for Proxmox VE" \
		--release="$(PACKAGE) $(VERSION)" scripts/pve-leilfs > $@.tmp
	mv $@.tmp $@

.PHONY: install
install: all
	install -d $(PLUGINDIR)/LeilFSPlugin $(JSDIR) $(HELPERDIR) $(SBINDIR) $(MAN8DIR)
	install -m 0644 src/PVE/Storage/Custom/LeilFSPlugin.pm $(PLUGINDIR)/
	install -m 0644 src/PVE/Storage/Custom/LeilFSPlugin/Servers.pm $(PLUGINDIR)/LeilFSPlugin/
	install -m 0644 www/leilfs-storage.js $(JSDIR)/
	install -m 0755 scripts/webui-hook scripts/cleanup-mounts $(HELPERDIR)/
	install -m 0755 scripts/pve-leilfs $(SBINDIR)/
	install -m 0644 pve-leilfs.8 $(MAN8DIR)/

# t/plugin.t, t/servers.t and t/api.t need the Perl modules of Proxmox VE and
# t/webform.js needs Node.js. Each is skipped where its requirement is missing.
.PHONY: check
check:
	perl t/webui-hook.t
	perl t/plugin.t
	perl t/servers.t
	perl t/api.t
	if command -v node >/dev/null; then node t/webform.js; else echo "t/webform.js skipped: no node"; fi

# The form in the real web interface, in a headless browser. Needs Playwright
# and the files of the web interface, see t/browser/README.md.
.PHONY: check-browser
check-browser:
	node t/browser/form.test.js

# The plugin on two Proxmox VE nodes with a LeilFS, in privileged containers.
# Needs Docker, see t/proxmox/README.md.
.PHONY: check-proxmox
check-proxmox:
	t/proxmox/run

.PHONY: deb
deb:
	dpkg-buildpackage -b -us -uc

.PHONY: clean
clean:
	rm -f pve-leilfs.8 pve-leilfs.8.tmp
