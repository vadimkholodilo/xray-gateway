#!/usr/bin/env bash
# Builds the unattended gateway installer ISO.
#
#   cp config.env.example config.env && $EDITOR config.env
#   ./os/build-iso.sh [path/to/config.env]
#
# Output: out/xray-gateway-installer.iso — write it to a USB stick, boot the
# mini PC from it, wait until it powers off, remove the stick, power on.
#
# Host requirements: bash (3.2+ is fine, stock macOS works), tar, and Docker.
# All ISO tooling (xorriso, cpio, gpg, mkpasswd) runs inside a small Debian
# container (os/installer/Dockerfile), so the build behaves the same on
# macOS and Linux. Step-by-step manual equivalent: README.md, "Building by hand".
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

# --- Docker builder image ---------------------------------------------------
ensure_image() {
    [ -n "${IMAGE_READY:-}" ] && return
    command -v docker >/dev/null || die "Docker is required: https://docs.docker.com/get-docker/"
    docker info >/dev/null 2>&1 || die "cannot talk to Docker — is it running? (Linux: are you in the 'docker' group?)"
    log "preparing builder image ($IMAGE)"
    docker build -q -t "$IMAGE" "$REPO/os/installer" >/dev/null || die "docker build failed"
    IMAGE_READY=1
}

# --- Password hash ----------------------------------------------------------
hash_password() { # reads password on stdin, prints sha-512 crypt hash
    ensure_image
    docker run --rm -i "$IMAGE" mkpasswd -m sha-512 -s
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

# Copy the repo without .git, out/ and config.env. In a git checkout use git's
# view (tracked + untracked-but-not-ignored); in a downloaded ZIP use find.
if git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    (cd "$REPO" && git ls-files --cached --others --exclude-standard)
else
    (cd "$REPO" && find . -type f ! -path './.git/*' ! -path './out/*' \
        ! -name config.env ! -name .DS_Store | sed 's|^\./||')
fi | while IFS= read -r f; do [ -e "$REPO/$f" ] && printf '%s\n' "$f"; done \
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

# Render a template: replace every @@VAR@@ with its value.
render() {
    local content name
    content=$(<"$1")
    for name in GW_HOSTNAME GW_DOMAIN GW_ADMIN_USER GW_ADMIN_PASSWORD_HASH GW_IP \
                GW_NETMASK GW_ROUTER GW_DNS GW_TIMEZONE GW_LOCALE GW_KEYMAP; do
        content=${content//"@@$name@@"/"${!name}"}
    done
    case $content in *@@[A-Z]*@@*) die "unrendered placeholder left in $1" ;; esac
    printf '%s\n' "$content"
}
render "$REPO/os/installer/preseed.cfg.tpl" >"$STAGE/preseed.cfg"

find "$STAGE" -type d -exec chmod 755 {} +
find "$STAGE" -type f -exec chmod 644 {} +
find "$STAGE" -type f -name '*.sh' -exec chmod 755 {} +

# --- Repack ISO -------------------------------------------------------------
ensure_image
# --user: output files belong to you, not root. :z relabels the mount for
# SELinux hosts (Fedora/RHEL) and is ignored elsewhere.
docker run --rm --user "$(id -u):$(id -g)" \
    -e DEBIAN_CD_URL -e DEBIAN_CD_KEY -e XGW_SKIP_GPG \
    -v "$REPO:/work:z" -w /work "$IMAGE" \
    os/installer/repack-iso.sh out/stage out/xray-gateway-installer.iso

cat <<EOF

Done: $ISO

Write it to a USB stick (this ERASES the stick), on macOS or Linux:
  ./os/flash-usb.sh

Then boot the mini PC from the stick. The install wipes its internal disk
and powers off when finished. Remove the stick, power on, and connect:
  ssh $GW_ADMIN_USER@$GW_HOSTNAME.local     (or ssh $GW_ADMIN_USER@$GW_IP)

The ISO embeds your password hash and network settings — keep it private.
EOF
