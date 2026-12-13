# os module

Core operating system: an unattended Debian installer, and the base
configuration every gateway gets.

The full build → write → install flow, including how to do each step by
hand and troubleshooting, is in the [top-level README](../README.md#what-happens-step-by-step).
This file covers what the module configures and why.

| File | Role |
|------|------|
| `build-iso.sh` | Checks config, stages the payload, runs `installer/repack-iso.sh` in Docker |
| `flash-usb.sh` | Writes and verifies the USB stick (macOS + Linux) |
| `installer/preseed.cfg.tpl` | Debian installer answers (network, accounts, partitioning, packages, `late_command`) |
| `installer/select-disk.sh` | Runs inside the installer and picks the internal target disk |
| `installer/usb-log.sh` | Runs inside the installer and copies its logs to the stick's `XGWLOGS` partition every 10 s, then writes the final result |
| `installer/repack-iso.sh` | Downloads and verifies Debian, appends the payload to the initrd, adds the log partition, repacks the ISO |
| `installer/grub.cfg`, `installer/isolinux.cfg` | Boot menus (UEFI / BIOS): beep, then auto-start the text installer |
| `installer/Dockerfile` | Build toolchain image (xorriso, cpio, gnupg, mkpasswd, dosfstools, mtools) |
| `provision.sh` + `files/` | Base configuration applied on the gateway |

## What provision.sh sets up

| Area | Setting |
|------|---------|
| SSH | Key-only login. Root login, passwords and keyboard-interactive are off. Only `GW_ADMIN_USER` may log in. |
| Accounts | Root is locked. The admin password works only for the console and sudo. |
| Updates | `unattended-upgrades` installs security updates, point releases and stable-updates daily, removes unused kernels and dependencies, and reboots at `GW_REBOOT_TIME` when an update needs it. `needrestart` restarts services automatically. |
| Power | A short press of the power button triggers a clean shutdown (logind `HandlePowerKey=poweroff`, ignoring inhibitor locks). Sleep, suspend and hibernate are masked, and the lid switch is ignored. The default service stop timeout is 30 s, while `unattended-upgrades` keeps its own longer timeout so a running upgrade finishes first. |
| Power loss | The GRUB kernel command line gets `fsck.repair=yes` (repair at boot without asking) and `panic=10` (reboot after a kernel panic). `xray-gateway-dpkg-recover.service` runs `dpkg --configure -a` at boot. Upgrades run in small steps (`MinimalSteps`). |
| mDNS | Avahi announces `<GW_HOSTNAME>.local`, with addresses only. It announces no services or host info, never repeats mDNS traffic between networks (no reflector), and doesn't use wide-area DNS-SD. Avahi's example service files are removed. |
| Forwarding | IPv4 forwarding is on. Traffic from the LAN subnet (worked out from `GW_IP`/`GW_NETMASK`) to anywhere outside it is forwarded and **masqueraded** to the gateway's IP. IPv6 is never forwarded. |
| Firewall | nftables blocks inbound traffic by default and allows SSH, ICMP, and mDNS (UDP 5353, only from the LAN subnet and link-local IPv6). Forwarding allows only LAN → non-LAN IPv4 plus replies. Other modules add rules in `/etc/nftables.d/NN-*.nft`. |
| sysctl | Hides kernel pointers and dmesg, blocks unprivileged BPF, ignores redirects and source routing, and **never sends ICMP redirects** (on a one-NIC gateway, redirects would tell clients to bypass it). |
| Journald | Persistent logs, capped at 200 MB / 1 month. |

`provision.sh` is idempotent. It adds SSH keys from config but never removes
keys you added by hand.

## Why masquerade?

The gateway sits on the same LAN as the clients and the router, with one
network port. Without SNAT the router would send replies straight back to the
client, because the client is on-link. The gateway would then see only the
outgoing half of each connection, and conntrack would drop the rest as
invalid. Masquerading makes replies come back through the gateway. This was
checked in a Docker test: without the `nat` table, the forwarded connections
time out.

## Why not a read-only root filesystem?

A read-only root would make power cuts harmless, but it conflicts with
automatic security updates, which must write to `/usr`, `/etc` and
`/var/lib/dpkg`. The usual workarounds all have real costs:

- **RAM overlay** (overlayroot style): updates and config changes vanish on
  reboot, so the box never stays patched.
- **Remounting read-write around each apt run:** remounting read-only again
  is often refused while upgraded libraries are still open, so the root
  quietly stays writable.
- **A/B system images:** robust, but a large project in itself.

Instead, this module removes the actual risks:

| Risk | What handles it |
|------|-----------------|
| Losing data that hasn't been written yet | Clean shutdown on a short press of the power button |
| Filesystem corruption | ext4 journaling, plus `fsck.repair=yes` at boot |
| Packages broken by an interrupted update | Shutdown waits for a running upgrade; `dpkg --configure -a` at boot; small upgrade steps |
| Boot hanging at a console prompt | `fsck.repair=yes`, `panic=10` |

If you want a truly frozen box later (no automatic updates), an optional
overlay mode can be added as its own module.

## Safety notes

- **Any machine that boots this USB stick will have its internal disk
  erased** after a 10-second menu. Label the stick. To cancel, choose
  "Abort" (UEFI) or type `local` (BIOS).
- The installer powers off rather than rebooting. A reboot with the stick
  still inserted could start the installer again.
- The ISO contains your password hash and network settings. Keep it private.
- If the static IP is wrong for your network, the installer can't reach the
  mirror and stops to ask questions. Connect a screen in that case.
- `current` on cdimage.debian.org always points to the latest stable release.
  To pin a release, set `DEBIAN_CD_URL` to an archived directory.

## Overrides

- SSH: put settings in `/etc/ssh/sshd_config.d/05-local.conf`. sshd uses the
  first value it reads, so this file must sort before `10-`.
- Firewall: add `/etc/nftables.d/50-local.nft` containing lines such as
  `add rule inet filter input tcp dport 8080 accept`.

## Testing the ISO in a VM

```sh
qemu-system-x86_64 -m 2G -enable-kvm -drive file=disk.qcow2,if=virtio \
    -drive file=out/xray-gateway-installer.iso,format=raw,if=none,id=usb \
    -device qemu-xhci -device usb-storage,drive=usb -boot menu=on
```

Create the disk with `qemu-img create -f qcow2 disk.qcow2 16G`. On macOS,
drop `-enable-kvm`. Expect it to be slow.
