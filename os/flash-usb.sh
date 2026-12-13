#!/usr/bin/env bash
# Writes the installer ISO to a USB stick on macOS or Linux, then verifies it.
#
#   ./os/flash-usb.sh --list                 # show USB disks that qualify
#   ./os/flash-usb.sh                        # pick the stick interactively
#   ./os/flash-usb.sh --disk disk4           # macOS disk id   (see --list)
#   ./os/flash-usb.sh --disk sdb             # Linux disk name (see --list)
#   ./os/flash-usb.sh --iso path/to/other.iso
#
# Everything the gateway needs is already inside the ISO (see build-iso.sh),
# so writing the ISO is the only step. Manual equivalent: README.md,
# "Writing the USB stick by hand".
#
# Safety: only whole, physical, USB-attached disks are offered (never the
# disk the running system boots from); you must type the disk id to confirm;
# disks over 256 GB need a second confirmation (more likely a backup drive
# than a USB stick).
#
# Bash 3.2 compatible (stock macOS). No extra packages needed.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ISO="$REPO/out/xray-gateway-installer.iso"
DISK=""
LIST_ONLY=0
BIG_DISK_BYTES=$((256 * 1000 * 1000 * 1000))

die()  { echo "flash-usb: ERROR: $*" >&2; exit 1; }
log()  { echo "flash-usb: $*"; }
usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
    case $1 in
        --iso)  [ $# -ge 2 ] || usage 1; ISO=$2; shift 2 ;;
        --disk) [ $# -ge 2 ] || usage 1; DISK=${2#/dev/}; shift 2 ;;
        --list) LIST_ONLY=1; shift ;;
        -h|--help) usage 0 ;;
        *) echo "unknown argument: $1" >&2; usage 1 ;;
    esac
done

human() { # bytes -> "15.5 GB" (decimal, like Finder / disk vendors)
    awk -v b="$1" 'BEGIN { split("B KB MB GB TB", u); i = 1
        while (b >= 1000 && i < 5) { b /= 1000; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

# ===========================================================================
# Platform layer. Each platform defines:
#   os_candidates        print qualifying disk ids, one per line
#   os_size DISK         size in bytes
#   os_describe DISK     one-line summary
#   os_show DISK         partition table / volumes for the confirmation
#   os_unmount DISK      unmount every volume on DISK
#   os_write ISO DISK    raw write
#   os_readback DISK N   print the first N bytes of DISK, bypassing caches
#   os_eject DISK        detach safely
#   sha256               hash stdin -> hex
# ===========================================================================
case $(uname -s) in
Darwin)
    for t in diskutil plutil shasum dd; do command -v "$t" >/dev/null || die "missing $t"; done
    dkey() { printf '%s' "$1" | plutil -extract "$2" raw -o - - 2>/dev/null || true; }

    os_candidates() {
        local d plist
        for d in $(diskutil list external physical | sed -nE 's|^/dev/(disk[0-9]+).*|\1|p'); do
            plist=$(diskutil info -plist "$d") || continue
            [ "$(dkey "$plist" WholeDisk)" = true ] || continue
            [ "$(dkey "$plist" Internal)" = false ] || continue
            [ "$(dkey "$plist" VirtualOrPhysical)" != Virtual ] || continue
            [ "$(dkey "$plist" BusProtocol)" = USB ] || continue
            echo "$d"
        done
    }
    os_size() { dkey "$(diskutil info -plist "$1")" TotalSize; }
    os_describe() {
        local plist; plist=$(diskutil info -plist "$1")
        printf '%-8s %10s  %s\n' "$1" "$(human "$(dkey "$plist" TotalSize)")" "$(dkey "$plist" MediaName)"
    }
    os_show() { diskutil list "$1"; }
    os_unmount() { diskutil unmountDisk force "/dev/$1" >/dev/null; }
    # /dev/rdiskN (raw device) is many times faster than /dev/diskN.
    os_write() {
        if dd if=/dev/zero of=/dev/null count=1 status=progress 2>/dev/null; then
            $SUDO dd if="$1" of="/dev/r$2" bs=4m status=progress
        else
            log "(this macOS dd cannot show progress — please wait)"
            $SUDO dd if="$1" of="/dev/r$2" bs=4m
        fi
    }
    os_readback() {
        $SUDO dd if="/dev/r$1" bs=4m count=$(( ($2 + 4194303) / 4194304 )) 2>/dev/null | head -c "$2"
    }
    os_eject() { diskutil eject "/dev/$1" >/dev/null; }
    sha256() { shasum -a 256 | cut -d' ' -f1; }
    ;;

Linux)
    for t in lsblk findmnt dd sha256sum; do command -v "$t" >/dev/null || die "missing $t (util-linux/coreutils)"; done

    # Disk(s) holding / — never offered, even if USB-attached. lsblk -s walks
    # up through LVM/crypt/RAID layers to the physical disk(s).
    root_src=$(findmnt -nvo SOURCE / 2>/dev/null || true)
    root_disks=" $(lsblk -nrso NAME,TYPE "$root_src" 2>/dev/null | awk '$2 == "disk" { printf "%s ", $1 }' || true)"

    os_candidates() {
        local name tran type
        lsblk -dnro NAME,TRAN,TYPE | while read -r name tran type; do
            [ "$type" = disk ] || continue
            [ "$tran" = usb ] || continue
            case $root_disks in *" $name "*) continue ;; esac
            echo "$name"
        done
    }
    os_size() { lsblk -dnbo SIZE "/dev/$1" | tr -d ' '; }
    os_describe() {
        printf '%-8s %10s  %s\n' "$1" "$(human "$(os_size "$1")")" \
            "$(lsblk -dno VENDOR,MODEL "/dev/$1" | tr -s ' ' | sed 's/^ //')"
    }
    os_show() { lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT "/dev/$1"; }
    os_unmount() {
        local dev mnt
        lsblk -nrpo NAME,MOUNTPOINT "/dev/$1" | while read -r dev mnt; do
            [ -n "$mnt" ] || continue
            case $mnt in /|/boot|/boot/*|/home|/usr|/var) die "$dev is mounted at $mnt — refusing" ;; esac
            log "unmounting $dev ($mnt)"
            $SUDO umount "$dev"
        done
    }
    os_write() { $SUDO dd if="$1" of="/dev/$2" bs=4M conv=fsync status=progress; }
    os_readback() {
        $SUDO blockdev --flushbufs "/dev/$1" 2>/dev/null || true
        $SUDO dd if="/dev/$1" bs=4M count=$(( ($2 + 4194303) / 4194304 )) iflag=direct 2>/dev/null | head -c "$2"
    }
    os_eject() {
        if command -v udisksctl >/dev/null; then
            udisksctl power-off -b "/dev/$1" >/dev/null 2>&1 && return
        fi
        command -v eject >/dev/null && $SUDO eject "/dev/$1" 2>/dev/null && return
        log "could not eject automatically; it is safe to unplug (data is synced)"
    }
    sha256() { sha256sum | cut -d' ' -f1; }
    ;;

*) die "unsupported OS $(uname -s) — see README.md, 'Writing the USB stick by hand'" ;;
esac

# ===========================================================================
# Common flow
# ===========================================================================
found=$(os_candidates)

if [ "$LIST_ONLY" = 1 ]; then
    if [ -z "$found" ]; then log "no USB disks found"; exit 0; fi
    for d in $found; do os_describe "$d"; done
    exit 0
fi

[ -f "$ISO" ] || die "no ISO at $ISO — run ./os/build-iso.sh first"
iso_size=$(wc -c <"$ISO" | tr -d ' ')
if [ -f "$REPO/config.env" ] && [ "$REPO/config.env" -nt "$ISO" ]; then
    log "WARNING: config.env is newer than the ISO — rebuild with ./os/build-iso.sh?"
fi

[ -n "$found" ] || die "no USB disk found (plug in the stick, then: $0 --list)"

if [ -z "$DISK" ]; then
    echo "USB disks:"
    for d in $found; do echo "  $(os_describe "$d")"; done
    if [ "$(printf '%s\n' "$found" | wc -l | tr -d ' ')" = 1 ]; then
        DISK=$found
    else
        read -rp "Which disk? " DISK
        DISK=${DISK#/dev/}
    fi
fi

case " $(printf '%s' "$found" | tr '\n' ' ') " in
    *" $DISK "*) ;;
    *) die "$DISK is not a physical USB disk — refusing (see $0 --list)" ;;
esac

disk_size=$(os_size "$DISK")
[ "${disk_size:-0}" -ge "$iso_size" ] || die "$DISK ($(human "$disk_size")) is smaller than the ISO ($(human "$iso_size"))"

echo
echo "About to ERASE this disk and write the installer to it:"
echo
os_show "$DISK" | sed 's/^/    /'
echo
echo "    ISO: $ISO ($(human "$iso_size"))"
echo
if [ "$disk_size" -gt "$BIG_DISK_BYTES" ]; then
    echo "!!! $DISK is $(human "$disk_size") — that is large for a USB stick."
    echo "!!! Make sure this is not a backup or data drive."
    read -rp "Type 'big disk is fine' to continue: " ans
    [ "$ans" = "big disk is fine" ] || die "aborted"
fi
read -rp "Type the disk id ($DISK) to confirm: " ans
[ "$ans" = "$DISK" ] || die "aborted (you typed '$ans')"

if [ -n "$SUDO" ]; then log "requesting sudo (raw disk access)"; sudo -v; fi

os_unmount "$DISK"
log "writing — this takes a few minutes"
[ "$(uname -s)" = Darwin ] && log "macOS may then say the disk is not readable: click Ignore"
os_write "$ISO" "$DISK"
sync

log "verifying (reading back $(human "$iso_size"))"
os_unmount "$DISK" 2>/dev/null || true   # desktops may auto-mount the new stick
want=$(sha256 <"$ISO")
# head closes the pipe early by design; don't let SIGPIPE fail the script.
got=$(set +o pipefail; os_readback "$DISK" "$iso_size" | sha256)
[ "$want" = "$got" ] || die "verification FAILED: stick does not match the ISO (bad stick?)"
log "verified OK (sha256 $want)"

os_eject "$DISK" && log "done — you can unplug $DISK"

cat <<EOF

Next: plug the stick into the mini PC and boot from it (often F7/F11/F12/Esc
for the boot menu). The install wipes the internal disk and powers off when
done. Remove the stick and power on again.
EOF
