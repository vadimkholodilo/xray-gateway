#!/bin/sh
# Runs inside debian-installer (busybox ash) as partman/early_command.
# Chooses the internal disk to install onto. Never picks the install media,
# removable devices, USB-attached disks or anything smaller than 4 GiB.
# Preference: NVMe > SATA/virtio > eMMC; first match wins within a class.

log() {
    logger -t xgw-select-disk "$*" 2>/dev/null
    echo "xgw-select-disk: $*" >&2
}

# /dev/sdb1 -> sdb, /dev/nvme0n1p1 -> nvme0n1, /dev/sdb -> sdb
parent_disk() {
    name=${1#/dev/}
    if [ -e "/sys/class/block/$name/partition" ]; then
        name=$(basename "$(readlink -f "/sys/class/block/$name/..")")
    fi
    echo "$name"
}

media=""
while read -r dev mnt _rest; do
    if [ "$mnt" = /cdrom ]; then
        media=$(parent_disk "$dev")
        break
    fi
done </proc/mounts

min_sectors=8388608 # 4 GiB in 512-byte sectors
best=""
best_rank=99

for sys in /sys/block/*; do
    name=${sys##*/}
    case $name in
        loop*|ram*|sr*|fd*|zram*|dm-*|md*|mmcblk*boot*|mmcblk*rpmb) continue ;;
    esac
    [ "$name" = "$media" ] && continue
    [ "$(cat "$sys/removable" 2>/dev/null)" = 1 ] && continue
    size=$(cat "$sys/size" 2>/dev/null || echo 0)
    [ "$size" -ge "$min_sectors" ] || continue
    case $(readlink -f "$sys") in */usb*) continue ;; esac

    case $name in
        nvme*) rank=1 ;;
        sd*|vd*|hd*|xvd*) rank=2 ;;
        mmcblk*) rank=3 ;;
        *) rank=4 ;;
    esac
    if [ "$rank" -lt "$best_rank" ]; then
        best=$name
        best_rank=$rank
    fi
done

if [ -z "$best" ]; then
    log "no suitable internal disk found (media: ${media:-unknown}); partman will ask"
    exit 0
fi

log "target disk: /dev/$best (install media: ${media:-unknown})"
debconf-set partman-auto/disk "/dev/$best"
debconf-set grub-installer/bootdev "/dev/$best"
