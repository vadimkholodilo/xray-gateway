#!/bin/sh
# Runs inside debian-installer (busybox ash). Copies the installer logs to the
# small FAT partition labelled XGWLOGS that build-iso.sh appends to the ISO,
# so a headless install can be diagnosed by plugging the stick into a laptop.
#
#   usb-log.sh start           background loop (preseed/early_command)
#   usb-log.sh finish RESULT   final copy + clean unmount (late_command)
#
# Files on the stick (XGWLOGS volume):
#   status.txt                 IN PROGRESS / SUCCESS / FAILED + uptime
#   installer-syslog.txt       full debian-installer log
#   partman.txt                partitioning log
#   xray-gateway-install.txt   output of /opt/xray-gateway/install.sh
#   previous/                  the run before this one

LABEL=XGWLOGS
MNT=/var/run/xgw-logs
PIDFILE=/var/run/xgw-logs.pid
RESULT=/var/run/xgw-result
INTERVAL=10

log() { echo "xgw-usb-log: $*" >>/var/log/syslog; }

# Partition labelled XGWLOGS on the disk the installer booted from (/cdrom).
find_part() {
    dev=""
    while read -r d m _rest; do
        if [ "$m" = /cdrom ]; then dev=$d; break; fi
    done </proc/mounts
    [ -n "$dev" ] || return 1
    disk=${dev#/dev/}
    if [ -e "/sys/class/block/$disk/partition" ]; then
        disk=$(basename "$(readlink -f "/sys/class/block/$disk/..")")
    fi
    for p in /sys/class/block/"$disk"/"$disk"*; do
        [ -e "$p/partition" ] || continue
        part=/dev/${p##*/}
        if blkid "$part" 2>/dev/null | grep -q "LABEL=\"$LABEL\""; then
            echo "$part"
            return 0
        fi
    done
    return 1
}

is_mounted() { grep -q " $MNT " /proc/mounts; }

do_mount() {
    part=$1
    mkdir -p "$MNT"
    modprobe vfat 2>/dev/null; modprobe nls_cp437 2>/dev/null; modprobe nls_utf8 2>/dev/null
    mount -t vfat -o noatime "$part" "$MNT" || return 1
    # Keep the previous run for comparison.
    if [ -f "$MNT/status.txt" ]; then
        rm -rf "$MNT/previous"
        mkdir -p "$MNT/previous"
        for f in "$MNT"/*.txt; do [ -f "$f" ] && mv -f "$f" "$MNT/previous/"; done
    fi
    log "logging to $part"
}

# snap SRC NAME — copy atomically (write temp file, then rename).
snap() {
    [ -f "$1" ] || return 0
    cp "$1" "$MNT/$2.tmp" 2>/dev/null && mv -f "$MNT/$2.tmp" "$MNT/$2"
}

sync_logs() {
    is_mounted || return 0
    state=$(cat "$RESULT" 2>/dev/null || echo "IN PROGRESS (or stopped at a question — see installer-syslog.txt)")
    printf 'state: %s\nuptime: %s s since installer boot\n' \
        "$state" "$(cut -d. -f1 /proc/uptime)" >"$MNT/status.tmp" \
        && mv -f "$MNT/status.tmp" "$MNT/status.txt"
    snap /var/log/syslog installer-syslog.txt
    snap /var/log/partman partman.txt
    snap /target/var/log/xray-gateway-install.log xray-gateway-install.txt
    sync
}

case ${1:-} in
    start)
        # Detach completely so debconf does not wait for us.
        (
            exec </dev/null >/dev/null 2>&1
            # Wait for the install media to be mounted, then for our partition.
            while :; do
                part=$(find_part) && do_mount "$part" && break
                sleep 3
            done
            while :; do
                sync_logs
                sleep "$INTERVAL"
            done
        ) &
        echo $! >"$PIDFILE"   # $$ inside the subshell would be the parent's PID
        ;;
    finish)
        echo "${2:-UNKNOWN}" >"$RESULT"
        [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null
        # The loop may not have mounted yet (e.g. very fast install).
        if ! is_mounted; then part=$(find_part) && do_mount "$part"; fi
        sync_logs
        is_mounted && umount "$MNT"
        ;;
    *)
        echo "usage: $0 start | finish RESULT" >&2
        exit 2
        ;;
esac
exit 0
