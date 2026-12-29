#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# A quick run through the plugin on a Proxmox VE node with a real LeilFS:
# adds a storage, checks that it is mounted once and in its own scope, tries
# input that must be refused, unmounts and lets it remount ten times,
# allocates and frees an image, and removes the storage again. It covers
# parts of tests 1, 2, 5 and 10 of TESTING.md and replaces none of them.
#
#   t/cluster/smoke.sh --yes <master> <subfolder> [<storage ID>]
#
# It CHANGES THE STORAGE CONFIGURATION of the cluster: it adds and removes
# the storage <storage ID> (default: leilsmoke). Do not run it on a cluster
# you cannot afford to disturb. Written without a cluster at hand: read it
# before you run it, and report what it prints.

# functions called from the trap and through other functions
# shellcheck disable=SC2317

set -u

if [ "${1:-}" != "--yes" ]; then
    sed -n '5,17p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi
master=${2:?master}
subfolder=${3:?subfolder}
id=${4:-leilsmoke}
mountpoint=/mnt/pve/$id
unit="pve-leilfs-mnt-pve-$id.scope"

failed=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; failed=1; }
note() { printf '      %s\n' "$1"; }

case "$id" in
    *[!a-z0-9]*) echo "use a storage ID of lower-case letters and digits for this script" >&2; exit 2 ;;
esac
cfg=/etc/pve/storage.cfg
exists() { [ -e "$cfg" ] && grep -q "^[a-z][a-z0-9_-]*: $id\$" "$cfg"; }
# the lines of the section of the storage, and no line of the next one
section() { awk -v head="leilfs: $id" '$0 == head { on = 1; next } /^[^ \t#]/ { on = 0 } on' "$cfg"; }
if exists; then
    echo "storage '$id' exists already" >&2
    exit 2
fi

mounts() { findmnt -n "$mountpoint" | wc -l; }
active() { pvesm status --storage "$id" 2>/dev/null | awk -v id="$id" '$1 == id { print $3 }'; }
wait_for() { # wait_for <seconds> <command...>: until the command succeeds
    local seconds=$1; shift
    local i=0
    while [ "$i" -lt $(( seconds * 2 )) ]; do
        if "$@"; then return 0; fi
        sleep 0.5; i=$(( i + 1 ))
    done
    return 1
}
is_active() { [ "$(active)" = active ]; }
one_mount() { [ "$(mounts)" -eq 1 ]; }
no_mount() { [ "$(mounts)" -eq 0 ]; }

scratch=$(mktemp -d) || exit 2

cleanup() {
    if exists; then pvesm remove "$id" >/dev/null 2>&1; fi
    rm -rf "$scratch"
}
trap cleanup EXIT

echo "== input that must be refused"
refuse() {
    local what=$1; shift
    if pvesm add leilfs "$id" "$@" >/dev/null 2>&1; then
        fail "accepted: $what"
        pvesm remove "$id" >/dev/null 2>&1
    else
        pass "refused: $what"
    fi
}
refuse "a master with ';'" --lfsmaster 'a;b'
refuse "a master that starts with '-'" --lfsmaster -m
refuse "options with ';'" --lfsmaster "$master" --lfsoptions 'a;b'
refuse "an empty option" --lfsmaster "$master" --lfsoptions 'ro,,x'
refuse "the option nonempty" --lfsmaster "$master" --lfsoptions 'ro,nonempty'
refuse "the option DEBUG" --lfsmaster "$master" --lfsoptions 'DEBUG'
refuse "the option sfsdelayedinit" --lfsmaster "$master" --lfsoptions 'ro,sfsdelayedinit'
refuse "the /etc/fstab option nofail" --lfsmaster "$master" --lfsoptions 'nofail'
refuse "the option AskPassword" --lfsmaster "$master" --lfsoptions 'AskPassword'
refuse "a subfolder with '..'" --lfsmaster "$master" --lfssubfolder '/a/../b'
refuse "a system directory as mount point" --lfsmaster "$master" --path /etc/leilfs
if exists; then fail "a refused storage is in storage.cfg"; else pass "nothing was written to storage.cfg"; fi

echo "== add"
if pvesm add leilfs "$id" --lfsmaster "$master" --lfssubfolder "$subfolder" --content images,iso; then
    pass "pvesm add"
else
    fail "pvesm add"
    exit 1
fi
if wait_for 30 is_active; then pass "the storage is active"; else fail "the storage is not active after 30 seconds"; journalctl -u pvestatd -n 5 --no-pager | sed 's/^/      | /'; fi
if one_mount; then pass "mounted once"; else fail "findmnt shows $(mounts) mounts on $mountpoint"; fi
if section | grep -q '^[[:space:]]*shared 1$'; then pass "the section has 'shared 1'"; else fail "no 'shared 1' in the section"; fi
if systemctl is-active --quiet "$unit"; then
    pass "the mount process runs in its own scope, $unit"
    systemctl status "$unit" --no-pager 2>/dev/null | grep -E 'leil-mount|sfsmount' | head -n 2 | sed 's/^/      | /'
else
    fail "the scope $unit is not active"
fi

echo "== unmount and mount again, ten times, with five activations at once"
started=$(date +%s)
round=1
while [ "$round" -le 10 ]; do
    if ! umount "$mountpoint"; then fail "round $round: umount"; break; fi
    pids=()
    for worker in 1 2 3 4 5; do
        pvesm list "$id" >/dev/null 2>"$scratch/round-$round-$worker" &
        pids+=("$!")
    done
    # one 'wait' for all of them would not tell whether one failed
    broken=0
    for pid in "${pids[@]}"; do wait "$pid" || broken=$(( broken + 1 )); done
    if [ "$broken" -ne 0 ]; then
        fail "round $round: $broken of 5 activations at once failed"
        cat "$scratch"/round-"$round"-* | sed 's/^/      | /'
        break
    fi
    if wait_for 30 one_mount; then :; else
        fail "round $round: $(mounts) mounts after 30 seconds"
        cat "$scratch"/round-"$round"-* | sed 's/^/      | /'
        break
    fi
    round=$(( round + 1 ))
done
[ "$round" -gt 10 ] && pass "ten rounds, no failed activation, one mount after each"
# The message is in the output of 'pvesm list' if that did the mount, and in
# the log if one of the services did.
if [ ! -e "$scratch/round-1-1" ]; then
    note "no round ran, so nothing can be said about the scope of the old mount"
elif ! journalctl -u pvestatd -u pvedaemon --since "@$started" --no-pager >"$scratch/journal" 2>&1; then
    fail "the log cannot be read: $(head -n 1 "$scratch/journal")"
elif grep -q "earlier mount is still running" "$scratch"/round-* "$scratch/journal"; then
    fail "found 'the process of an earlier mount is still running': the old process needed more than 5 seconds"
else
    pass "no round had to give up on the scope of the old mount"
fi

echo "== an image"
vmid=999999
# pvesm says "successfully created '<volume>'", possibly after warnings
volid=$(pvesm alloc "$id" "$vmid" "vm-$vmid-disk-0.raw" 64M 2>&1 | sed -n "s/^successfully created '\([^']*\)'\$/\1/p" | tail -n 1)
if [ -n "$volid" ]; then
    pass "allocated $volid"
    if [ -f "$mountpoint/images/$vmid/vm-$vmid-disk-0.raw" ]; then pass "its file is on LeilFS"; else fail "no file for $volid"; fi
    if pvesm free "$volid" >/dev/null 2>&1; then pass "freed it"; else fail "pvesm free $volid"; fi
else
    fail "pvesm alloc"
fi

echo "== remove"
if pvesm remove "$id"; then pass "pvesm remove"; else fail "pvesm remove"; fi
if wait_for 5 no_mount; then pass "unmounted on this node"; else fail "still mounted on this node"; fi
note "on the other nodes it is unmounted within about two minutes: check with 'findmnt $mountpoint' there"

echo
if [ "$failed" -eq 0 ]; then echo "Smoke test passed."; else echo "Smoke test FAILED."; fi
exit "$failed"
