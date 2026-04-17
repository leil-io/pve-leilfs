VERSION=0.1.1
PACKAGE=libpve-storage-custom-leilfs-perl
PREFIX=/usr
PERLDIR=$(PREFIX)/share/perl5
DOCDIR=$(PREFIX)/share/doc/$(PACKAGE)
PATCHDIR=$(PREFIX)/share/$(PACKAGE)

all:

install:
	install -d $(DESTDIR)$(PERLDIR)/PVE/Storage/Custom
	install -m 0644 PVE/Storage/Custom/LeilFSPlugin.pm $(DESTDIR)$(PERLDIR)/PVE/Storage/Custom/LeilFSPlugin.pm
	install -d $(DESTDIR)$(PATCHDIR)
	install -m 0644 debian/patches/pve-leilfs.patch $(DESTDIR)$(PATCHDIR)/

.PHONY: install all