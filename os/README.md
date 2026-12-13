# os module

Core operating system: an unattended Debian installer, and the base
configuration every gateway gets.

## How the installer works

`os/build-iso.sh` (runs on your computer):

1. Reads and checks `config.env`, then reads your SSH public key and the
   admin password hash (it asks for the password if no hash is set).
2. Stages the payload:
   - `preseed.cfg` is rendered from `installer/preseed.cfg.tpl`.
   - `xgw/` is a copy of the repo (git-tracked and untracked-but-not-ignored files).
   - `xgw/config/` holds `gateway.env` and `authorized_keys`.
3. Runs `installer/repack-iso.sh`, natively on Linux or in Docker otherwise. That script:
   - downloads the current Debian stable amd64 netinst ISO;
   - checks the checksum file's GPG signature against the Debian CD signing
     key, then checks the ISO's SHA512;
   - appends the payload to the installer initrd as an extra cpio archive;
   - replaces the GRUB/isolinux menus so the install starts on its own;
   - repacks the ISO with `xorriso -boot_image any replay`, so it still boots
     from USB in both BIOS and UEFI mode.

On the mini PC, debian-installer:

- reads `/preseed.cfg` from the initrd before asking anything;
- sets the static IP, locale, timezone and a locked root account, and creates
  the admin user with sudo;
- runs `installer/select-disk.sh` to pick the **internal** disk (it skips the
  USB stick and other removable or USB disks, and prefers NVMe, then SATA,
  then eMMC);
- partitions with the GPT "atomic" recipe (one root partition plus swap);
- installs a minimal system plus SSH;
- in `late_command`, copies the repo to `/opt/xray-gateway` and runs
  `install.sh` in the target chroot (log: `/var/log/xray-gateway-install.log`);
- **powers off** at the end.

## Writing the USB stick (macOS)

`os/flash-usb.sh` writes the ISO with `dd` to the raw device (`/dev/rdiskN`)
and reads it back to compare SHA-256. To prevent writing to the wrong disk:

- It offers only whole, physical, external disks on the USB bus.
- You must type the disk id (for example `disk4`) to confirm.
- Disks larger than 256 GB need a second confirmation.

The ISO already contains everything the gateway needs, so there is no
separate step to copy files. On macOS older than 13, `dd` can't show
progress, so the script installs `pv` with Homebrew. Use `--list` to see
which disks qualify.

## What provision.sh sets up

| Area | Setting |
|------|---------|
| SSH | Key-only login. Root login, passwords and keyboard-interactive are off. Only `GW_ADMIN_USER` may log in. |
| Accounts | Root is locked. The admin password works only for the console and sudo. |
| Updates | `unattended-upgrades` installs security updates, point releases and stable-updates daily, removes unused kernels and dependencies, and reboots at `GW_REBOOT_TIME` when an update needs it. `needrestart` restarts services automatically. |
| Forwarding | IPv4 forwarding is on. Traffic from the LAN subnet (worked out from `GW_IP`/`GW_NETMASK`) to anywhere outside it is forwarded and **masqueraded** to the gateway's IP. IPv6 is never forwarded. |
| Firewall | nftables blocks inbound traffic by default and allows SSH and ICMP. Forwarding allows only LAN → non-LAN IPv4 plus replies. Other modules add rules in `/etc/nftables.d/NN-*.nft`. |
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
