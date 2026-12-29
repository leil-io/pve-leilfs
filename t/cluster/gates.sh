#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (C) 2026 Leil Storage OÜ
#
# Checks what the plugin assumes about leil-mount (gates G1 to G3 of
# TESTING.md) on a node with the LeilFS client, without Proxmox VE being
# involved: it mounts the given folder on a temporary directory, looks, and
# unmounts again. It only reads from the file system.
#
#   t/cluster/gates.sh <master> [<port> [<subfolder>]]
#
# It exits with 0 if all checks passed, 1 if one failed, and 3 if none failed
# but some could not be made. Read it before you run it, and report what it
# prints.

# functions called from the trap and through other functions
# shellcheck disable=SC2317

set -u

master=${1:?usage: $0 <master> [<port> [<subfolder>]]}
port=${2:-9421}
subfolder=${3:-/}

failed=0
unchecked=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; failed=1; }
not_checked() { printf 'NOT CHECKED  %s\n' "$1"; unchecked=$(( unchecked + 1 )); }
note() { printf '      %s\n' "$1"; }

program=
for candidate in /usr/bin/leil-mount /usr/local/bin/leil-mount /usr/bin/sfsmount /usr/local/bin/sfsmount; do
    if [ -x "$candidate" ]; then program=$candidate; break; fi
done
if [ -z "$program" ]; then
    echo "neither leil-mount nor sfsmount in /usr/bin or /usr/local/bin" >&2
    exit 2
fi
note "mount program: $program"

mountpoint=$(mktemp -d /mnt/leilfs-gates.XXXXXX) || exit 2
output=$(mktemp) || exit 2

is_mounted() { findmnt -n "$mountpoint" >/dev/null 2>&1; }
# the processes of the mount program that serve our mount point
serving() { pgrep -f "^$program .*$mountpoint\$" || true; }

cleanup() {
    if is_mounted; then umount "$mountpoint" 2>/dev/null || umount -l "$mountpoint"; fi
    rmdir "$mountpoint" 2>/dev/null
    rm -f "$output"
}
trap cleanup EXIT

# Unmounts and says how long the process of the mount took to exit. The
# plugin waits up to five seconds for that before it mounts again.
unmount_and_time() {
    local pids start now
    pids=$(serving)
    umount "$mountpoint" || { fail "umount $mountpoint"; return; }
    if [ -z "$pids" ]; then
        not_checked "how long the process takes to exit after umount: it was not found"
        return
    fi
    start=$(date +%s%N)
    while [ -n "$(serving)" ]; do
        now=$(date +%s%N)
        if [ $(( (now - start) / 1000000 )) -gt 30000 ]; then break; fi
        sleep 0.1
    done
    now=$(date +%s%N)
    local ms=$(( (now - start) / 1000000 ))
    if [ -n "$(serving)" ]; then
        fail "after umount, the process ($pids) is still running after 30 seconds"
    elif [ "$ms" -gt 5000 ]; then
        fail "after umount, the process took $ms ms to exit: more than the 5 seconds the plugin waits"
    else
        pass "after umount, the process exited within $ms ms"
    fi
}

echo "== G1: the mount program returns once the file system is mounted"
start=$(date +%s%N)
"$program" -H "$master" -P "$port" -S "$subfolder" "$mountpoint" >"$output" 2>&1
status=$?
ms=$(( ($(date +%s%N) - start) / 1000000 ))
[ -s "$output" ] && sed 's/^/      | /' "$output"
if [ "$status" -ne 0 ]; then
    fail "the mount program exited with status $status"
    exit 1
fi
if [ "$ms" -lt 15000 ]; then pass "returned with status 0 after $ms ms"; else fail "took $ms ms (the plugin gives it 20 seconds)"; fi
if is_mounted; then pass "the file system is mounted when it returns"; else
    sleep 10
    if is_mounted; then note "mounted only some time after the program returned (the plugin waits up to 10 seconds)"; else fail "nothing is mounted on $mountpoint"; exit 1; fi
fi
pids=$(serving)
if [ -n "$pids" ]; then
    pass "a process keeps serving the mount (pid $(echo "$pids" | tr '\n' ' '))"
else
    not_checked "that a process keeps serving the mount: none found by the command line '$program ... $mountpoint'"
    note "It may run under another name: look at 'ps' yourself. The checks of that process are left out."
fi
holding=0
readable=0
for pid in $pids; do
    for fd in "/proc/$pid/fd"/*; do
        target=$(readlink "$fd" 2>/dev/null) || continue
        readable=1
        if [ "$target" = "$output" ]; then holding=1; fi
    done
done
if [ "$holding" -eq 1 ]; then
    fail "that process keeps the output of its parent open: the plugin would wait 20 seconds on every mount"
elif [ "$readable" -eq 1 ]; then
    pass "that process does not keep the output of its parent open"
elif [ -z "$pids" ]; then
    not_checked "whether that process keeps the output of its parent open: it was not found"
else
    not_checked "whether that process keeps the output of its parent open: its open files cannot be read"
fi
if ls "$mountpoint" >/dev/null 2>&1; then pass "the folder can be listed"; else fail "ls $mountpoint"; fi

echo "== G2: the mount is a FUSE mount"
fstype=$(findmnt -no FSTYPE "$mountpoint")
source=$(findmnt -no SOURCE "$mountpoint")
note "type '$fstype', source '$source'"
case "$fstype" in
    fuse|fuse.*) pass "type '$fstype' is what the plugin looks for" ;;
    *) fail "type '$fstype': the plugin only accepts 'fuse' and 'fuse.<name>' (\$MOUNT_FSTYPE_RE)" ;;
esac
unmount_and_time

echo "== G3: -o more than once, and option names in any case"
# noexec, because it is off unless it is asked for; nodev and nosuid are always on
if "$program" -H "$master" -P "$port" -S "$subfolder" -o ro -o noexec "$mountpoint" >"$output" 2>&1; then
    options=$(findmnt -no OPTIONS "$mountpoint")
    note "options: $options"
    case ",$options," in *,ro,*) pass "'-o ro' is in effect" ;; *) fail "'-o ro' is not in effect" ;; esac
    case ",$options," in *,noexec,*) pass "'-o noexec' is in effect, so both options were taken" ;; *) fail "'-o noexec' is not in effect" ;; esac
    unmount_and_time
else
    sed 's/^/      | /' "$output"
    fail "the mount program refused two -o options"
fi
if "$program" -H "$master" -P "$port" -S "$subfolder" -o RO "$mountpoint" >"$output" 2>&1; then
    options=$(findmnt -no OPTIONS "$mountpoint")
    case ",$options," in
        *,ro,*) pass "'-o RO' is taken as 'ro': option names are not case-sensitive, as the plugin assumes" ;;
        *) note "'-o RO' was accepted but the mount is not read-only: tell Leil Storage" ;;
    esac
    unmount_and_time
else
    note "'-o RO' is refused by the mount program (the plugin refuses its list of options in any case anyway)"
fi

echo
if [ "$failed" -ne 0 ]; then
    echo "At least one gate FAILED. Checks that could not be made: $unchecked."
    exit 1
elif [ "$unchecked" -ne 0 ]; then
    echo "No gate failed, but $unchecked checks could NOT be made: see 'NOT CHECKED' above."
    exit 3
fi
echo "All gates passed."
