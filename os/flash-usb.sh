#!/usr/bin/env bash
# Writes the installer ISO to a USB stick on macOS, then verifies it.
#
#   ./os/flash-usb.sh --list                 # show USB disks that qualify
#   ./os/flash-usb.sh                        # pick the stick interactively
#   ./os/flash-usb.sh --disk disk4           # target a specific stick
#   ./os/flash-usb.sh --iso path/to/other.iso
#
# Everything the gateway needs is already inside the ISO (see build-iso.sh),
# so writing the ISO is the only step.
#
# Safety: only whole, physical, external USB disks are offered; you must type
# the disk id to confirm; disks over 256 GB need a second confirmation (they
# are more likely a backup drive than a USB stick).
#
# Linux equivalent:  sudo dd if=out/xray-gateway-installer.iso of=/dev/sdX bs=4M conv=fsync status=progress
#
# Bash 3.2 compatible (stock macOS).
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ISO="$REPO/out/xray-gateway-installer.iso"
DISK=""
LIST_ONLY=0
BIG_DISK_BYTES=$((256 * 1000 * 1000 * 1000))

die()  { echo "flash-usb: ERROR: $*" >&2; exit 1; }
log()  { echo "flash-usb: $*"; }
usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
    case $1 in
        --iso)  [ $# -ge 2 ] || usage 1; ISO=$2; shift 2 ;;
        --disk) [ $# -ge 2 ] || usage 1; DISK=${2#/dev/}; DISK=${DISK#r}; shift 2 ;;
        --list) LIST_ONLY=1; shift ;;
        -h|--help) usage 0 ;;
        *) echo "unknown argument: $1" >&2; usage 1 ;;
    esac
done

[ "$(uname -s)" = Darwin ] || die "this script is for macOS; on Linux use dd (see header)"
for t in diskutil plutil shasum; do command -v "$t" >/dev/null || die "missing $t"; done

# --- Disk inspection --------------------------------------------------------
# dkey <plist> <key> — read one key from `diskutil info -plist` output.
dkey() { printf '%s' "$1" | plutil -extract "$2" raw -o - - 2>/dev/null || true; }

human() { # bytes -> "15.5 GB" (decimal, like Finder)
    awk -v b="$1" 'BEGIN { split("B KB MB GB TB", u); i = 1
        while (b >= 1000 && i < 5) { b /= 1000; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}

# Prints "diskN" for every whole disk that is external + physical + USB.
candidates() {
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

describe() { # diskN -> one-line summary
    local plist name size
    plist=$(diskutil info -plist "$1")
    name=$(dkey "$plist" MediaName)
    size=$(dkey "$plist" TotalSize)
    printf '%-8s %10s  %s\n' "$1" "$(human "${size:-0}")" "${name:-unknown device}"
}

found=$(candidates)

if [ "$LIST_ONLY" = 1 ]; then
    if [ -z "$found" ]; then log "no external USB disks found"; exit 0; fi
    for d in $found; do describe "$d"; done
    exit 0
fi

# --- ISO checks -------------------------------------------------------------
[ -f "$ISO" ] || die "no ISO at $ISO — run ./os/build-iso.sh first"
iso_size=$(stat -f %z "$ISO")
if [ -f "$REPO/config.env" ] && [ "$REPO/config.env" -nt "$ISO" ]; then
    log "WARNING: config.env is newer than the ISO — rebuild with ./os/build-iso.sh?"
fi

# --- Choose target ----------------------------------------------------------
[ -n "$found" ] || die "no external USB disk found (plug in the stick, then: $0 --list)"

if [ -z "$DISK" ]; then
    count=$(printf '%s\n' "$found" | wc -l | tr -d ' ')
    echo "External USB disks:"
    for d in $found; do echo "  $(describe "$d")"; done
    if [ "$count" = 1 ]; then
        DISK=$found
    else
        read -rp "Which disk (e.g. disk4)? " DISK
        DISK=${DISK#/dev/}
    fi
fi

case " $(printf '%s' "$found" | tr '\n' ' ') " in
    *" $DISK "*) ;;
    *) die "$DISK is not an external physical USB disk — refusing (see $0 --list)" ;;
esac

plist=$(diskutil info -plist "$DISK")
disk_size=$(dkey "$plist" TotalSize)
[ "${disk_size:-0}" -ge "$iso_size" ] || die "$DISK ($(human "$disk_size")) is smaller than the ISO ($(human "$iso_size"))"

# --- Confirm ----------------------------------------------------------------
echo
echo "About to ERASE this disk and write the installer to it:"
echo
diskutil list "$DISK" | sed 's/^/    /'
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

# --- Write ------------------------------------------------------------------
log "requesting sudo (needed for raw disk access)"
sudo -v

log "unmounting $DISK"
diskutil unmountDisk force "/dev/$DISK" >/dev/null

# /dev/rdiskN (raw device) is many times faster than /dev/diskN on macOS.
raw="/dev/r$DISK"
log "writing — macOS may show 'disk not readable' afterwards: click Ignore"
if dd if=/dev/zero of=/dev/null count=1 status=progress 2>/dev/null; then
    sudo dd if="$ISO" of="$raw" bs=4m status=progress
else
    # Older macOS dd lacks status=progress; use pv for a progress bar.
    if ! command -v pv >/dev/null; then
        command -v brew >/dev/null || die "need Homebrew to install pv (https://brew.sh)"
        log "installing pv via Homebrew"
        brew install pv
    fi
    pv "$ISO" | sudo dd of="$raw" bs=4m
fi
sync

# --- Verify -----------------------------------------------------------------
log "verifying (reading back $(human "$iso_size"))"
diskutil unmountDisk force "/dev/$DISK" >/dev/null 2>&1 || true
want=$(shasum -a 256 "$ISO" | cut -d' ' -f1)
blocks=$(( (iso_size + 4194303) / 4194304 ))
# head closes the pipe early by design; don't let SIGPIPE fail the script.
got=$(set +o pipefail
      sudo dd if="$raw" bs=4m count="$blocks" 2>/dev/null | head -c "$iso_size" \
          | shasum -a 256 | cut -d' ' -f1)
[ "$want" = "$got" ] || die "verification FAILED: stick does not match the ISO (bad stick?)"
log "verified OK (sha256 $want)"

diskutil eject "/dev/$DISK" >/dev/null && log "ejected $DISK — you can unplug it"

cat <<EOF

Next: plug the stick into the mini PC and boot from it (often F7/F11/F12/Esc
for the boot menu). The install wipes the internal disk and powers off when
done. Remove the stick and power on again.
EOF
