#!/usr/bin/env bash
# os module: base hardening and self-maintenance for the gateway.
# Idempotent. Run via /opt/xray-gateway/install.sh (installer or over SSH).
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$HERE/../lib/common.sh"
FILES="$HERE/files"

require_root
load_config

# ---------------------------------------------------------------------------
step "Base packages"
DEBIAN_FRONTEND=noninteractive apt-get update -q
apt_install openssh-server sudo unattended-upgrades apt-listchanges \
    needrestart nftables ca-certificates curl avahi-daemon

# ---------------------------------------------------------------------------
step "Admin SSH keys"
home=$(getent passwd "$GW_ADMIN_USER" | cut -d: -f6) \
    || die "user $GW_ADMIN_USER does not exist"
install -d -m 700 -o "$GW_ADMIN_USER" -g "$GW_ADMIN_USER" "$home/.ssh"
ak="$home/.ssh/authorized_keys"
[ -f "$ak" ] || install -m 600 -o "$GW_ADMIN_USER" -g "$GW_ADMIN_USER" /dev/null "$ak"
# Add configured keys; never remove keys added by hand later.
while IFS= read -r key; do
    [ -n "$key" ] || continue
    grep -qxF "$key" "$ak" || printf '%s\n' "$key" >>"$ak"
done <"$GW_ETC/authorized_keys"
[ -s "$ak" ] || die "no SSH keys for $GW_ADMIN_USER — refusing to disable password login"

# ---------------------------------------------------------------------------
step "SSH hardening (key-only, no root)"
# sshd uses the FIRST value it sees and reads sshd_config.d/*.conf in order,
# so a local override must sort before 10- (e.g. 05-local.conf).
write_file 644 /etc/ssh/sshd_config.d/10-xray-gateway.conf <<EOF
# Managed by xray-gateway (os module). Overrides: 05-local.conf
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowUsers $GW_ADMIN_USER
X11Forwarding no
AllowAgentForwarding no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
mkdir -p /run/sshd
if ! sshd -t; then
    rm -f /etc/ssh/sshd_config.d/10-xray-gateway.conf
    die "sshd config test failed; hardening drop-in removed"
fi
svc enable ssh
svc reload ssh

# ---------------------------------------------------------------------------
step "Automatic updates"
install_file 644 "$FILES/apt/20auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades
write_file 644 /etc/apt/apt.conf.d/52xray-gateway-unattended-upgrades <<EOF
// Managed by xray-gateway (os module).
// Debian's 50unattended-upgrades already covers the security archive; also
// take stable point releases and stable-updates.
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=\${distro_codename},label=Debian";
    "origin=Debian,codename=\${distro_codename}-updates,label=Debian";
    "origin=Debian,codename=\${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-WithUsers "true";
Unattended-Upgrade::Automatic-Reboot-Time "$GW_REBOOT_TIME";
Unattended-Upgrade::SyslogEnable "true";
// Upgrade in small steps so a power cut interrupts as little as possible.
Unattended-Upgrade::MinimalSteps "true";
Dpkg::Options { "--force-confdef"; "--force-confold"; };
EOF
# Restart affected services automatically after library upgrades.
install_file 644 "$FILES/needrestart.conf" /etc/needrestart/conf.d/50-xray-gateway.conf
svc enable apt-daily.timer
svc enable apt-daily-upgrade.timer
# Its stop hook makes shutdown wait until a running upgrade has finished.
svc enable unattended-upgrades

# ---------------------------------------------------------------------------
step "Power button + power-loss resilience"
# Short press of the power button = clean shutdown (handled by logind).
install_file 644 "$FILES/power/logind.conf" /etc/systemd/logind.conf.d/50-xray-gateway.conf
install_file 644 "$FILES/power/system.conf" /etc/systemd/system.conf.d/50-xray-gateway.conf
# A gateway must never suspend.
for t in sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target; do
    svc mask "$t"
done
# Finish package operations that a power cut interrupted, at boot.
install_file 644 "$FILES/power/xray-gateway-dpkg-recover.service" \
    /etc/systemd/system/xray-gateway-dpkg-recover.service
# Repair filesystems at boot without a console prompt; reboot after a panic.
install_file 644 "$FILES/power/grub.cfg" /etc/default/grub.d/50-xray-gateway.cfg
if command -v update-grub >/dev/null && [ -d /boot/grub ]; then
    update-grub 2>&1 | sed 's/^/    /'
else
    warn "update-grub not available; kernel options apply after the next GRUB update"
fi
if ! in_chroot; then
    systemctl daemon-reload
    systemctl daemon-reexec          # pick up DefaultTimeoutStopSec
    systemctl kill -s HUP systemd-logind \
        || warn "could not signal systemd-logind; power button config applies after reboot"
fi
svc enable xray-gateway-dpkg-recover.service

# ---------------------------------------------------------------------------
step "mDNS (reachable as $GW_HOSTNAME.local)"
install_file 644 "$FILES/avahi/avahi-daemon.conf" /etc/avahi/avahi-daemon.conf
# Avahi ships example service files (e.g. SFTP); announce nothing but our name.
find /etc/avahi/services -name '*.service' -type f -delete 2>/dev/null || true
svc enable avahi-daemon
svc restart avahi-daemon

# ---------------------------------------------------------------------------
step "Kernel / network hardening (sysctl)"
install_file 644 "$FILES/sysctl.conf" /etc/sysctl.d/60-xray-gateway-os.conf
svc restart systemd-sysctl

# ---------------------------------------------------------------------------
step "Firewall + forwarding (nftables)"
lan=$(lan_cidr "$GW_IP" "$GW_NETMASK")
log "LAN subnet: $lan"
install_file 644 "$FILES/nftables/nftables.conf" /etc/nftables.conf
tpl=$(<"$FILES/nftables/10-os-base.nft.tpl")
printf '%s\n' "${tpl//@@LAN_NET@@/$lan}" | write_file 644 /etc/nftables.d/10-os-base.nft
if ! in_chroot; then
    nft -c -f /etc/nftables.conf || die "nftables config does not parse; not applied"
fi
svc enable nftables
svc restart nftables

# ---------------------------------------------------------------------------
step "Journald limits"
install_file 644 "$FILES/journald.conf" /etc/systemd/journald.conf.d/50-xray-gateway.conf
svc restart systemd-journald

log "os module complete"
