#!/usr/bin/env bash
# Builds the unattended gateway installer ISO.
#
#   cp config.env.example config.env && $EDITOR config.env
#   ./os/build-iso.sh [path/to/config.env]
#
# Output: out/xray-gateway-installer.iso — write it to a USB stick, boot the
# mini PC from it, wait until it powers off, remove the stick, power on.
#
# Runs on Linux natively, or anywhere with Docker (macOS). Host side is kept
# bash 3.2 compatible for stock macOS.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CONFIG=${1:-$REPO/config.env}
OUT="$REPO/out"
STAGE="$OUT/stage"
ISO="$OUT/xray-gateway-installer.iso"
IMAGE=xray-gateway-iso-builder

die() { echo "build-iso: ERROR: $*" >&2; exit 1; }
log() { echo "build-iso: $*"; }

# --- Load and validate config -----------------------------------------------
[ -f "$CONFIG" ] || die "no config at $CONFIG — run: cp config.env.example config.env"
set -a
# shellcheck disable=SC1090
. "$CONFIG"
set +a

: "${GW_HOSTNAME:=xray-gw}" "${GW_DOMAIN:=lan}" "${GW_ADMIN_USER:=gwadmin}"
: "${GW_ADMIN_PASSWORD_HASH:=}" "${GW_SSH_PUBKEY_FILE:=$HOME/.ssh/id_ed25519.pub}"
: "${GW_IP:?set GW_IP}" "${GW_NETMASK:?set GW_NETMASK}" "${GW_ROUTER:?set GW_ROUTER}"
: "${GW_DNS:=1.1.1.1 9.9.9.9}" "${GW_TIMEZONE:=Etc/UTC}" "${GW_LOCALE:=en_US.UTF-8}"
: "${GW_KEYMAP:=us}" "${GW_REBOOT_TIME:=04:00}"

ipv4='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
for v in GW_IP GW_NETMASK GW_ROUTER; do
    [[ ${!v} =~ $ipv4 ]] || die "$v is not an IPv4 address: ${!v}"
done
# shellcheck disable=SC2086 # split on dots on purpose
ip2int() { local IFS=.; set -- $1; echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 )); }
for v in GW_IP GW_NETMASK GW_ROUTER; do
    for o in $(IFS=.; echo ${!v}); do [ "$o" -le 255 ] || die "$v has an octet > 255: ${!v}"; done
done
mask=$(ip2int "$GW_NETMASK")
inv=$(( ~mask & 0xFFFFFFFF ))
[ $(( inv & (inv + 1) )) -eq 0 ] && [ "$mask" -ne 0 ] || die "GW_NETMASK is not a valid netmask: $GW_NETMASK"
[ $(( $(ip2int "$GW_IP") & mask )) -eq $(( $(ip2int "$GW_ROUTER") & mask )) ] \
    || die "GW_ROUTER ($GW_ROUTER) is not in the same subnet as GW_IP ($GW_IP/$GW_NETMASK)"
[ "$GW_IP" != "$GW_ROUTER" ] || die "GW_IP and GW_ROUTER must differ"
[ $(( $(ip2int "$GW_IP") & inv )) -ne 0 ] && [ $(( $(ip2int "$GW_IP") & inv )) -ne "$inv" ] \
    || die "GW_IP is the network or broadcast address"
for d in $GW_DNS; do [[ $d =~ $ipv4 ]] || die "GW_DNS entry is not IPv4: $d"; done
[[ $GW_HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "bad GW_HOSTNAME"
[[ $GW_DOMAIN =~ ^[a-z0-9.-]+$ ]] || die "bad GW_DOMAIN"
[[ $GW_ADMIN_USER =~ ^[a-z][a-z0-9-]{0,30}$ ]] || die "bad GW_ADMIN_USER"
[ "$GW_ADMIN_USER" != root ] || die "GW_ADMIN_USER must not be root"
[[ $GW_REBOOT_TIME =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || die "GW_REBOOT_TIME must be HH:MM"

# --- SSH public key(s) ------------------------------------------------------
keyfile=${GW_SSH_PUBKEY_FILE/#\~/$HOME}
[ -r "$keyfile" ] || die "cannot read SSH public key file: $keyfile"
grep -q 'PRIVATE KEY' "$keyfile" && die "$keyfile is a PRIVATE key — point to the .pub file"
pubkeys=$(grep -E '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[a-z0-9]+|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) ' "$keyfile" || true)
[ -n "$pubkeys" ] || die "no SSH public keys found in $keyfile"

# --- Docker fallback --------------------------------------------------------
have_native_tools() {
    [ "$(uname -s)" = Linux ] || return 1
    local t
    for t in xorriso cpio gzip curl sha512sum gpg; do command -v "$t" >/dev/null || return 1; done
}
ensure_image() {
    command -v docker >/dev/null || die "need Docker (or a Linux host with xorriso cpio curl gpg)"
    log "preparing builder image ($IMAGE)"
    docker build -q -t "$IMAGE" "$REPO/os/installer" >/dev/null
}

# --- Password hash ----------------------------------------------------------
hash_password() { # reads password on stdin, prints crypt hash
    local pw h
    IFS= read -r pw
    # shellcheck disable=SC2016 # literal $6$ prefix
    if h=$(printf '%s' "$pw" | openssl passwd -6 -stdin 2>/dev/null) && [[ $h == '$6$'* ]]; then
        printf '%s\n' "$h"
    elif command -v mkpasswd >/dev/null; then
        printf '%s\n' "$pw" | mkpasswd -m sha-512 -s
    else
        ensure_image
        printf '%s\n' "$pw" | docker run --rm -i "$IMAGE" mkpasswd -m sha-512 -s
    fi
}

if [ -z "$GW_ADMIN_PASSWORD_HASH" ]; then
    [ -t 0 ] || die "GW_ADMIN_PASSWORD_HASH is empty and no terminal to prompt on"
    read -rsp "Password for '$GW_ADMIN_USER' (console + sudo): " pw1; echo
    read -rsp "Repeat: " pw2; echo
    [ "$pw1" = "$pw2" ] || die "passwords do not match"
    [ ${#pw1} -ge 12 ] || die "use at least 12 characters"
    GW_ADMIN_PASSWORD_HASH=$(printf '%s\n' "$pw1" | hash_password)
    unset pw1 pw2
    log "tip: put this in config.env to skip the prompt next time:"
    log "  GW_ADMIN_PASSWORD_HASH='$GW_ADMIN_PASSWORD_HASH'"
fi
[[ $GW_ADMIN_PASSWORD_HASH =~ ^\$(6|y|5)\$ ]] || die "GW_ADMIN_PASSWORD_HASH is not a sha-512/yescrypt crypt hash"

# --- Stage payload ----------------------------------------------------------
# stage/preseed.cfg       -> /preseed.cfg in the installer
# stage/xgw/              -> repo copy, becomes /opt/xray-gateway on the box
# stage/xgw/config/       -> per-device config, moved to /etc/xray-gateway
log "staging payload"
rm -rf "$STAGE"
mkdir -p "$STAGE/xgw/config"
trap 'rm -rf "$STAGE"' EXIT

# Copy tracked + untracked-but-not-ignored files (skips .git, out/, config.env).
(cd "$REPO" && git ls-files --cached --others --exclude-standard) \
    | while IFS= read -r f; do [ -e "$REPO/$f" ] && printf '%s\n' "$f"; done \
    >"$OUT/.payload-files"
COPYFILE_DISABLE=1 tar -C "$REPO" -cf - -T "$OUT/.payload-files" | tar -C "$STAGE/xgw" -xf -
rm -f "$OUT/.payload-files"

# Non-secret device settings for the on-box modules (sourced by bash).
{
    echo "# Generated by os/build-iso.sh — per-device settings."
    for v in GW_HOSTNAME GW_DOMAIN GW_ADMIN_USER GW_IP GW_NETMASK GW_ROUTER \
             GW_DNS GW_TIMEZONE GW_REBOOT_TIME; do  # keep in sync with os/provision.sh
        printf '%s=%q\n' "$v" "${!v}"
    done
} >"$STAGE/xgw/config/gateway.env"
printf '%s\n' "$pubkeys" >"$STAGE/xgw/config/authorized_keys"

# Render preseed: replace every @@VAR@@ with its value.
render() {
    local content name
    content=$(<"$1")
    for name in GW_HOSTNAME GW_DOMAIN GW_ADMIN_USER GW_ADMIN_PASSWORD_HASH GW_IP \
                GW_NETMASK GW_ROUTER GW_DNS GW_TIMEZONE GW_LOCALE GW_KEYMAP; do
        content=${content//"@@$name@@"/"${!name}"}
    done
    case $content in *@@GW_*) die "unrendered placeholder left in $1" ;; esac
    printf '%s\n' "$content"
}
render "$REPO/os/installer/preseed.cfg.tpl" >"$STAGE/preseed.cfg"

find "$STAGE" -type d -exec chmod 755 {} +
find "$STAGE" -type f -exec chmod 644 {} +
find "$STAGE" -type f -name '*.sh' -exec chmod 755 {} +

# --- Repack ISO -------------------------------------------------------------
if have_native_tools; then
    "$REPO/os/installer/repack-iso.sh" "$STAGE" "$ISO"
else
    ensure_image
    docker run --rm --user "$(id -u):$(id -g)" \
        -e DEBIAN_CD_URL -e DEBIAN_CD_KEY -e XGW_SKIP_GPG \
        -v "$REPO:/work" -w /work "$IMAGE" \
        os/installer/repack-iso.sh out/stage out/xray-gateway-installer.iso
fi

cat <<EOF

Done: $ISO

Write it to a USB stick (this ERASES the stick):
  macOS:  ./os/flash-usb.sh
  Linux:  sudo dd if="$ISO" of=/dev/sdX bs=4M conv=fsync status=progress

Then boot the mini PC from the stick. The install wipes its internal disk
and powers off when finished. Remove the stick, power on, and connect:
  ssh $GW_ADMIN_USER@$GW_IP

The ISO embeds your password hash and network settings — keep it private.
EOF
