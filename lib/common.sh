# shellcheck shell=bash
# Shared helpers for scripts that run ON the gateway (Debian, bash 5).
# Source it; do not execute it.

GW_ROOT=${GW_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}
GW_ETC=${GW_ETC:-/etc/xray-gateway}

log()  { printf '[%s] %s\n' "${GW_MODULE:-xgw}" "$*"; }
step() { printf '\n[%s] ==> %s\n' "${GW_MODULE:-xgw}" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "${GW_MODULE:-xgw}" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "${GW_MODULE:-xgw}" "$*" >&2; exit 1; }

require_root() { [ "$(id -u)" -eq 0 ] || die "must be run as root (use sudo)"; }

# True while running inside the installer's chroot (late_command).
# Services cannot be started there; they are only enabled for first boot.
in_chroot() {
    [ "${GW_INSTALLER:-0}" = 1 ] || systemd-detect-virt --quiet --chroot 2>/dev/null
}

load_config() {
    local f="$GW_ETC/gateway.env"
    [ -r "$f" ] || die "missing $f (written by the installer from config.env)"
    set -a
    # shellcheck disable=SC1090
    . "$f"
    set +a
}

apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        --no-install-recommends "$@"
}

# --- IPv4 helpers -----------------------------------------------------------
# shellcheck disable=SC2086 # split on dots on purpose
ipv4_to_int() { local IFS=.; set -- $1; echo $(( ($1 << 24) + ($2 << 16) + ($3 << 8) + $4 )); }
int_to_ipv4() { echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"; }

# lan_cidr IP NETMASK -> network/prefix, e.g. 192.168.1.0/24
lan_cidr() {
    local ip mask prefix=0 m
    ip=$(ipv4_to_int "$1"); mask=$(ipv4_to_int "$2"); m=$mask
    while [ $(( m & 0x80000000 )) -ne 0 ]; do prefix=$((prefix + 1)); m=$(( (m << 1) & 0xFFFFFFFF )); done
    echo "$(int_to_ipv4 $(( ip & mask )))/$prefix"
}

# install_file MODE SRC DST — copy a root-owned file, creating parent dirs.
install_file() { install -D -m "$1" -o root -g root "$2" "$3"; }

# write_file MODE DST — write stdin to a root-owned file.
write_file() {
    local tmp
    tmp=$(mktemp)
    cat >"$tmp"
    install -D -m "$1" -o root -g root "$tmp" "$2"
    rm -f "$tmp"
}

# svc ACTION UNIT — systemctl, except start/restart/reload are skipped
# inside the installer chroot (enable/disable still work offline).
svc() {
    local action=$1 unit=$2
    case $action in
        enable|disable|mask|unmask) systemctl "$action" "$unit" ;;
        *)
            if in_chroot; then
                log "chroot: skipping '$action $unit' (takes effect on first boot)"
            else
                systemctl "$action" "$unit"
            fi
            ;;
    esac
}
