# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# A Proxmox VE node for tests, with the plugin of this tree. See README.md.
# Build it from the root of the repository, or let ./run do it.

ARG LEILFS_TAG=5.13.0-1-ubuntu-24.04

# The LeilFS programs come from its images, with the libraries they need.
FROM leilfs/leil-client:${LEILFS_TAG} AS client
COPY t/proxmox/collect-program /
RUN sh /collect-program leil-mount leil
FROM leilfs/leil-master:${LEILFS_TAG} AS master
COPY t/proxmox/collect-program /
RUN sh /collect-program leil-master && cp /opt/leil/templates/metadata.sfs.empty /out/
FROM leilfs/leil-chunkserver:${LEILFS_TAG} AS chunkserver
COPY t/proxmox/collect-program /
RUN sh /collect-program leil-chunkserver

FROM debian:trixie AS package
RUN apt-get update && apt-get install -y --no-install-recommends build-essential debhelper
COPY . /src/plugin
RUN cd /src/plugin && dpkg-buildpackage -b -us -uc -d

FROM debian:trixie
ENV container=docker DEBIAN_FRONTEND=noninteractive
ADD --checksum=sha256:136673be77aba35dcce385b28737689ad64fd785a797e57897589aed08db6e45 \
    --chmod=644 https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg \
    /usr/share/keyrings/proxmox-archive-keyring.gpg
COPY t/proxmox/proxmox.sources /etc/apt/sources.list.d/
# No service starts while packages are installed.
RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d && chmod 755 /usr/sbin/policy-rc.d \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        systemd systemd-sysv dbus ca-certificates curl iproute2 procps kmod openssh-server \
        pve-manager proxmox-storage-plugin-tests ifupdown2 fuse3 \
        e2fsprogs busybox-static swtpm swtpm-tools pve-edk2-firmware-ovmf \
        debootstrap extlinux syslinux-common fdisk make python3 \
    && rm -f /etc/apt/sources.list.d/pve-enterprise.sources /etc/ssh/ssh_host_* \
    && rm -rf /var/lib/apt/lists/*
COPY --from=package /src/*.deb /root/
RUN apt-get install -y --no-install-recommends /root/libpve-storage-custom-leilfs-perl_*_all.deb \
    && rm -f /usr/sbin/policy-rc.d
COPY --from=client /out /opt/leilfs
COPY --from=master /out /opt/leilfs
COPY --from=chunkserver /out /opt/leilfs
COPY t/proxmox/node/ /
RUN for p in leil leil-mount leil-master leil-chunkserver; do ln -s /opt/leilfs/start "/usr/bin/$p"; done \
    && mkdir -p /var/log/journal \
    && systemctl enable test-node.service \
    && systemctl mask pve-firewall.service proxmox-firewall.service pvefw-logger.service \
        spiceproxy.service pve-ha-crm.service pve-ha-lrm.service watchdog-mux.service \
        postfix.service systemd-networkd-wait-online.service
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
