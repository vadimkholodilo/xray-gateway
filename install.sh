#!/usr/bin/env bash
# Entry point ON the gateway: applies modules in order. Idempotent — safe to
# re-run over SSH after pulling changes:
#   sudo /opt/xray-gateway/install.sh          # all modules
#   sudo /opt/xray-gateway/install.sh os       # selected modules
# The Debian installer runs it once from preseed late_command (in a chroot).
set -euo pipefail

GW_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export GW_ROOT
# shellcheck source=lib/common.sh
. "$GW_ROOT/lib/common.sh"

# Order matters: later modules may rely on earlier ones.
MODULES=(os)

require_root

# First run from the installer: the build staged per-device config next to
# the code. Move it to /etc so the code dir can be replaced freely later.
if [ -d "$GW_ROOT/config" ]; then
    log "installing staged config into $GW_ETC"
    install -d -m 755 "$GW_ETC"
    install -m 644 "$GW_ROOT/config/gateway.env" "$GW_ETC/gateway.env"
    install -m 644 "$GW_ROOT/config/authorized_keys" "$GW_ETC/authorized_keys"
    rm -rf "$GW_ROOT/config"
fi

if [ $# -gt 0 ]; then selected=("$@"); else selected=("${MODULES[@]}"); fi

for m in "${selected[@]}"; do
    case " ${MODULES[*]} " in
        *" $m "*) ;;
        *) die "unknown module '$m' (known: ${MODULES[*]})" ;;
    esac
    log "=== module: $m ==="
    GW_MODULE=$m bash "$GW_ROOT/$m/provision.sh"
done

log "done"
