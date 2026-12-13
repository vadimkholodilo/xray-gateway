#!/usr/bin/env bash
# Downloads and verifies the current Debian stable amd64 netinst ISO, then
# repacks it with the staged payload appended to the installer initrd and
# boot menus that start the unattended install.
#
# Usage: repack-iso.sh <stage-dir> <output.iso>
#   stage-dir  payload appended to the installer initrd (preseed.cfg, xgw/)
# Runs inside the builder container (os/installer/Dockerfile), started by
# os/build-iso.sh. Works on any Debian/Ubuntu host with: xorriso cpio gzip
# curl gnupg (coreutils). README.md "Building by hand" explains each step.
#
# Env:
#   DEBIAN_CD_URL   directory holding the ISO + SHA512SUMS
#                   (default: current stable on cdimage.debian.org)
#   DEBIAN_CD_KEY   fingerprint of the Debian CD signing key
#   XGW_SKIP_GPG=1  skip signature check (still verifies SHA512 over HTTPS)
set -euo pipefail

die() { echo "repack-iso: ERROR: $*" >&2; exit 1; }
log() { echo "repack-iso: $*"; }

[ $# -eq 2 ] || die "usage: $0 <stage-dir> <output.iso>"
stage=$(cd "$1" && pwd)
out=$2
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cache=${XGW_CACHE_DIR:-$(dirname "$out")/cache}
cd_url=${DEBIAN_CD_URL:-https://cdimage.debian.org/debian-cd/current/amd64/iso-cd}
cd_key=${DEBIAN_CD_KEY:-DF9B9C49EAA9298432589D76DA87E80D6294BE9B}

LOGS_MB=${XGW_LOGS_MB:-32}   # size of the XGWLOGS partition on the stick

for t in xorriso cpio gzip curl sha512sum mkfs.fat mcopy; do
    command -v "$t" >/dev/null || die "missing tool: $t"
done
[ -f "$stage/preseed.cfg" ] || die "$stage/preseed.cfg not found"

mkdir -p "$cache"
work=$(mktemp -d)
cleanup() {
    # Stop the gpg-agent/dirmngr started for our throwaway keyring.
    if [ -d "$work/gnupg" ]; then GNUPGHOME="$work/gnupg" gpgconf --kill all 2>/dev/null || true; fi
    rm -rf "$work"
}
trap cleanup EXIT

# --- Fetch and verify -------------------------------------------------------
log "fetching checksums from $cd_url"
curl -fsSL --proto '=https' "$cd_url/SHA512SUMS" -o "$cache/SHA512SUMS"

if [ "${XGW_SKIP_GPG:-0}" = 1 ]; then
    log "WARNING: XGW_SKIP_GPG=1, not verifying the checksum signature"
else
    command -v gpg >/dev/null || die "gpg not found (install it, or set XGW_SKIP_GPG=1)"
    curl -fsSL --proto '=https' "$cd_url/SHA512SUMS.sign" -o "$cache/SHA512SUMS.sign"
    export GNUPGHOME="$work/gnupg"
    mkdir -m 700 "$GNUPGHOME"
    # Fetch the key over HTTPS with curl rather than gpg --recv-keys (dirmngr
    # is flaky behind proxies/firewalls). Authenticity comes from the VALIDSIG
    # fingerprint check below, not from where the key was downloaded.
    curl -fsSL --proto '=https' \
        "https://keyring.debian.org/pks/lookup?op=get&options=mr&search=0x$cd_key" \
        | sed -n '/BEGIN PGP PUBLIC KEY BLOCK/,/END PGP PUBLIC KEY BLOCK/p' >"$work/cd-key.asc" \
        || die "could not download Debian CD signing key $cd_key (network? or set XGW_SKIP_GPG=1)"
    [ -s "$work/cd-key.asc" ] || die "keyserver returned no key for $cd_key"
    gpg --batch --quiet --import "$work/cd-key.asc" 2>/dev/null || die "could not import $cd_key"
    status=$(gpg --batch --status-fd 1 --verify "$cache/SHA512SUMS.sign" "$cache/SHA512SUMS" 2>/dev/null || true)
    grep -qE "^\[GNUPG:\] VALIDSIG .*$cd_key" <<<"$status" \
        || die "SHA512SUMS signature is NOT valid"
    log "checksum signature OK ($cd_key)"
fi

iso_name=$(grep -oE 'debian-[0-9.]+-amd64-netinst\.iso' "$cache/SHA512SUMS" | head -n1)
[ -n "$iso_name" ] || die "no amd64 netinst ISO listed in SHA512SUMS"
iso="$cache/$iso_name"

want_sha=$(awk -v n="$iso_name" '$2 == n || $2 == "*" n { print $1; exit }' "$cache/SHA512SUMS")
[ -n "$want_sha" ] || die "no checksum for $iso_name"
verify_iso() { [ "$(sha512sum "$iso" | cut -d' ' -f1)" = "$want_sha" ]; }

if [ -f "$iso" ] && verify_iso 2>/dev/null; then
    log "using cached $iso_name"
else
    log "downloading $iso_name"
    curl -fL --progress-bar --proto '=https' "$cd_url/$iso_name" -o "$iso.part"
    mv "$iso.part" "$iso"
    verify_iso || { rm -f "$iso"; die "checksum mismatch for $iso_name"; }
fi
log "ISO checksum OK"

# --- Build new initrd: original + appended cpio with our payload ------------
xorriso -osirrox on -indev "$iso" \
    -extract /install.amd/initrd.gz "$work/initrd.gz" >/dev/null 2>&1 \
    || die "could not extract /install.amd/initrd.gz"

# The kernel unpacks concatenated (compressed) cpio archives in order, so
# appending one adds /preseed.cfg and /xgw/... to the installer's root fs.
(cd "$stage" && find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort \
    | cpio --quiet -o -H newc -R 0:0) | gzip -9 >"$work/payload.gz"
cat "$work/initrd.gz" "$work/payload.gz" >"$work/initrd-new.gz"

# --- Writable log partition ---------------------------------------------------
# A small FAT16 image appended as partition 3. The ISO filesystem is
# read-only, so the installer writes its logs here (installer/usb-log.sh) and
# you can read them by plugging the stick into any computer.
mkfs.fat -F 16 -n XGWLOGS -C "$work/logs.img" $((LOGS_MB * 1024)) >/dev/null
cat >"$work/README.txt" <<'EOF'
xray-gateway installer logs
===========================
The installer copies its logs here every 10 seconds, and once more at the end.

status.txt                 SUCCESS, FAILED, or IN PROGRESS (= still running,
                           or stopped at a question / lost power)
installer-syslog.txt       full Debian installer log. Search for "error" and
                           look at the last lines to see where it stopped.
partman.txt                disk partitioning log
xray-gateway-install.txt   output of the gateway setup (install.sh)
previous/                  the same files from the run before

No screen on the mini PC, but Windows is still installed on it?
Plug this stick in, open this drive and run boot-usb-from-windows.cmd.
It makes the PC boot this stick once (UEFI only). The install then erases
the internal disk, including Windows.

More help: README.md -> Troubleshooting, in the xray-gateway repository.
EOF
mcopy -i "$work/logs.img" "$work/README.txt" ::README.txt
# Lets a UEFI PC whose firmware setup you can't reach (no matching screen)
# boot this stick once, from its existing Windows install.
mcopy -i "$work/logs.img" \
    "$here/windows/boot-usb-from-windows.ps1" "$here/windows/boot-usb-from-windows.cmd" ::

# --- Repack -----------------------------------------------------------------
args=(-indev "$iso" -outdev "$out"
      -map "$work/initrd-new.gz" /install.amd/initrd.gz
      -map "$here/grub.cfg" /boot/grub/grub.cfg)
if xorriso -osirrox on -indev "$iso" \
        -extract /isolinux/isolinux.cfg "$work/isolinux.orig" >/dev/null 2>&1 \
        && [ -f "$work/isolinux.orig" ]; then
    args+=(-map "$here/isolinux.cfg" /isolinux/isolinux.cfg)
fi
# Re-use the original El Torito / hybrid MBR / GPT / EFI boot setup, with one
# change: drop the Apple Partition Map (only used to boot old Intel Macs from
# the stick). macOS prefers APM over MBR/GPT, so with it present a Mac would
# not see the log partition. Then add the log partition (0x0e = FAT16 LBA).
args+=(-boot_image any replay
       -boot_image isolinux partition_entry=off
       -boot_image isolinux partition_entry=gpt_basdat
       -append_partition 3 0x0e "$work/logs.img")

rm -f "$out"
xorriso -report_about WARNING "${args[@]}"
[ -s "$out" ] || die "xorriso did not produce $out"
log "wrote $out (based on $iso_name)"
