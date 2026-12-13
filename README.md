# xray-gateway

Turn a cheap x86 mini PC into an Xray VPN gateway for your home network,
without buying an OpenWrt-capable router.

```
            Internet
               │
        ┌──────┴──────┐
        │ cheap router │  192.168.1.1   DHCP: hands out gateway = 192.168.1.2
        └──────┬──────┘
               │ LAN
   ┌───────────┼──────────────────┐
   │           │                  │
 clients ──►  mini PC (Debian) ──► router ──► Internet (via Xray)
             192.168.1.2, static IP, default route = router
```

- The **mini PC** runs Debian with a static IP. Its own default route is the router.
- The **router** keeps doing Wi-Fi/DHCP, but advertises the mini PC as the
  default gateway to clients.
- Clients' traffic goes through the mini PC, which sends it through Xray.

The box is headless: everything happens over SSH, and it updates itself.

## Status

| Step | Module | State |
|------|--------|-------|
| 1 | `os/` unattended Debian install, hardening, automatic updates, IPv4 forwarding + NAT, firewall | done |
| 2 | `xray/` Xray install, config, transparent proxy, kill switch | planned |
| 3 | `web/` subscription management UI | planned |

Until `xray/` exists, the gateway just routes: client traffic leaves through
the router unencrypted, the same as without the gateway.

## Contents

- [Requirements](#requirements)
- [Quick start](#quick-start)
- [What happens, step by step](#what-happens-step-by-step)
- [Following the install without a screen](#following-the-install-without-a-screen)
- [No screen at all? Start from Windows](#no-screen-at-all-start-from-windows)
- [Building by hand](#building-by-hand)
- [Writing the USB stick by hand](#writing-the-usb-stick-by-hand)
- [After the install](#after-the-install)
- [Power and shutdown](#power-and-shutdown)
- [Troubleshooting](#troubleshooting)
- [Router setup](#router-setup)
- [Layout](#layout)

## Requirements

**Your computer** (macOS or Linux; on Windows use WSL2, which is untested):

- [Docker](https://docs.docker.com/get-docker/). All ISO tooling runs in a
  small Debian container, so the build behaves the same on every OS. On
  Linux, your user needs to be in the `docker` group, or use rootless Docker.
- `bash`, `tar` and `git`. The stock macOS versions are fine.
- An SSH key pair. If you don't have one: `ssh-keygen -t ed25519`.
- A USB stick of 1 GB or more. **It will be erased.**

**The gateway:** any x86-64 (amd64) mini PC with wired Ethernet and at least
2 GB of storage. Its internal disk will be **erased**.

## Quick start

```sh
cp config.env.example config.env
$EDITOR config.env      # IP, router, SSH key, user (comments explain each)
./os/build-iso.sh       # asks for the admin password if no hash is set
./os/flash-usb.sh       # macOS or Linux: writes + verifies the stick
```

Next:

1. Plug the stick into the mini PC and connect it to the router with a cable.
2. Boot from the stick. The boot menu key is often F7, F11, F12 or Esc.
3. Wait about 10–20 minutes. The PC **powers off** when it's done. No
   screen needed. See [Following the install without a screen](#following-the-install-without-a-screen).
4. Remove the stick and power the PC on.
5. Connect with `ssh <GW_ADMIN_USER>@<GW_HOSTNAME>.local`, for example
   `ssh gwadmin@xray-gw.local`. The gateway announces its name on the LAN
   via mDNS. `ssh <GW_ADMIN_USER>@<GW_IP>` always works too.

## What happens, step by step

Knowing the stages makes it easier to see what went wrong if something
fails. Each one can also be done by hand, as the next sections show.

### 1. `os/build-iso.sh` (on your computer)

1. **Reads and checks `config.env`.** It catches IP and netmask mistakes, a
   router outside the subnet, invalid names, and a private key given where
   the public key belongs.
2. **Gets the admin password hash.** If `GW_ADMIN_PASSWORD_HASH` is empty, it
   asks for a password and hashes it with `mkpasswd` inside Docker. The
   password itself is never stored.
3. **Stages the payload** in `out/stage/`:
   ```
   out/stage/preseed.cfg            answers for the Debian installer,
                                    rendered from os/installer/preseed.cfg.tpl
   out/stage/xgw/                   copy of this repo (no .git, out/, config.env)
   out/stage/xgw/config/gateway.env per-device settings (no secrets)
   out/stage/xgw/config/authorized_keys   your SSH public key(s)
   ```
4. **Builds the Docker image** `xray-gateway-iso-builder` from
   `os/installer/Dockerfile` and runs `os/installer/repack-iso.sh` in it:
   1. **Downloads the current Debian stable netinst ISO** from
      cdimage.debian.org, along with its `SHA512SUMS` and `SHA512SUMS.sign`.
   2. **Checks the signature.** `SHA512SUMS` must be signed by the Debian CD
      signing key `DF9B 9C49 EAA9 2984 3258 9D76 DA87 E80D 6294 BE9B`, and
      the ISO must match its SHA512.
   3. **Adds the payload to the installer's initrd.** The installer runs from
      `/install.amd/initrd.gz`. The payload is packed as a second gzip'd cpio
      archive and appended to it. The Linux kernel unpacks both, so the
      installer starts with `/preseed.cfg` and `/xgw/` already in place.
   4. **Replaces the boot menus.** `/boot/grub/grub.cfg` (UEFI) and
      `/isolinux/isolinux.cfg` (BIOS) beep, then start the automated text
      installer after 10 seconds.
   5. **Creates the log partition.** A 32 MB FAT16 image labelled `XGWLOGS`
      holds a `README.txt` and the Windows helper that boots the stick once
      (see [No screen at all? Start from Windows](#no-screen-at-all-start-from-windows)).
   6. **Repacks the ISO** with `xorriso -boot_image any replay`. This keeps
      Debian's BIOS, UEFI and hybrid-USB boot setup. It drops the Apple
      Partition Map, which is only for booting old Intel Macs and would hide
      the log partition from macOS. It also appends `XGWLOGS` as partition 3.
5. **Result:** `out/xray-gateway-installer.iso`. The downloaded Debian ISO is
   cached in `out/cache/`.

### 2. `os/flash-usb.sh` (on your computer)

1. **Lists only whole, physical, USB-attached disks.** It never lists the
   disk your system runs from.
2. **Asks you to confirm.** It shows the disk's partitions, and you must type
   its id. Disks over 256 GB need a second confirmation.
3. **Writes and verifies.** It unmounts the disk, writes the ISO with `dd`,
   reads it back and compares SHA-256 checksums, then ejects the stick.

### 3. Debian installer (on the mini PC, 10–20 minutes, no screen needed)

1. **Boots** from the stick and **beeps** when the menu appears. After the
   10-second menu, the automated text-mode install starts.
2. **Reads `/preseed.cfg`** from the initrd before asking anything. Language,
   keyboard, network and every other question are pre-answered. It also
   starts `os/installer/usb-log.sh`, which copies the installer logs to the
   stick's `XGWLOGS` partition every 10 seconds.
3. **Configures the network.** It sets the static IP, netmask, router and
   DNS. DHCP is never used. It loads non-free firmware if the network card
   needs it.
4. **Picks the disk.** `os/installer/select-disk.sh` chooses the internal
   disk, preferring NVMe, then SATA, then eMMC. It skips the USB stick,
   removable disks, USB disks and anything under 4 GiB.
5. **Erases and partitions that disk.** It uses a GPT label, an EFI partition
   if the machine boots via UEFI, one root partition and swap.
6. **Installs Debian.** The packages come from deb.debian.org over HTTPS: a
   minimal system plus SSH, sudo, nftables and unattended-upgrades. Root is
   locked, and your admin user gets sudo.
7. **Runs the repo's own setup.** The installer's last step (preseed
   `late_command`) copies `/xgw` to `/opt/xray-gateway` and runs
   `/opt/xray-gateway/install.sh` in the new system. That moves the config to
   `/etc/xray-gateway/` and applies the `os` module: SSH hardening, automatic
   updates, power button shutdown and power-loss recovery, mDNS
   (`<hostname>.local`), sysctl, forwarding, firewall and log limits. See
   [os/README.md](os/README.md). The log is at
   `/var/log/xray-gateway-install.log`.
8. **Writes the result** (`SUCCESS` or `FAILED`) and the final logs to the
   stick, then unmounts it cleanly.
9. **Installs GRUB** to the chosen disk, including the fallback EFI path,
   then **powers off**. It powers off rather than rebooting, so it can't boot
   the stick again and reinstall.

## Following the install without a screen

| Signal | Meaning |
|--------|---------|
| **Beep** a few seconds after power-on | The stick booted and the menu is up. The install starts 10 s later. This needs a PC speaker or buzzer, which many mini PCs don't have. |
| **PC powers off** by itself | The install **succeeded**. Remove the stick and power on. |
| **PC still on** after about 30 minutes | It **failed** or is waiting at a question. Read the logs on the stick (below). |

**Logs on the USB stick.** Pull the stick, even while the PC is still on;
the logs are at most 10 seconds old. Plug it into any computer. A volume
called **`XGWLOGS`** appears, containing:

| File | Contents |
|------|----------|
| `status.txt` | `SUCCESS`, `FAILED (install.sh exit code N)` or `IN PROGRESS` (still running, waiting at a question, or lost power) |
| `installer-syslog.txt` | The full Debian installer log. The last lines show where it stopped. Search for `error`. |
| `partman.txt` | Disk partitioning log |
| `xray-gateway-install.txt` | Output of the gateway setup (`install.sh`) |
| `previous/` | The same files from the run before |

## No screen at all? Start from Windows

To boot the stick you normally pick it in the firmware's boot menu, and that
needs a screen. If you can't connect one (for example, the mini PC only has
VGA and your monitor only has HDMI), but the PC still runs Windows and you
can use it (for example with a screen reader or Remote Desktop), Windows can
choose the next boot device instead. This only works if the PC boots in
UEFI mode.

1. Plug the stick into the mini PC while Windows is running.
2. Open the drive called **`XGWLOGS`** in File Explorer and run
   **`boot-usb-from-windows.cmd`**. Choose Yes at the User Account Control
   prompt.
3. The script reads out its findings in plain text: UEFI or legacy BIOS,
   Secure Boot, the USB disks Windows sees and a numbered list of the
   firmware's boot entries. It points out which one looks like the stick.
   You type a number, then confirm with `yes`.
4. It asks whether to restart now. The PC boots the stick **once**, beeps,
   installs, erases the internal disk (including Windows) and powers off.

If the stick isn't in the list, restart Windows once with the stick plugged
in and run the script again; some firmware only lists USB devices that were
present at boot. To cancel after the script has run, before restarting:
`bcdedit /deletevalue {fwbootmgr} bootsequence` in an administrator prompt.

By hand, in an administrator PowerShell:

```powershell
bcdedit /enum '{current}'     # path must end in winload.efi (UEFI)
bcdedit /enum firmware        # find the stick's entry, copy its identifier
bcdedit /set '{fwbootmgr}' bootsequence '{the-identifier}'
Restart-Computer
```

If the PC boots in legacy BIOS mode, Windows can't do this. Use a VGA to HDMI
converter (input VGA, output HDMI; plain "HDMI to VGA" cables only work the
other way) or press the boot-menu key at power-on without seeing it.


## Building by hand

If `build-iso.sh` fails, you can do the same steps yourself. Run them in a
Debian container, or on any Debian or Ubuntu machine, from the repo root:

```sh
docker run -it --rm -v "$PWD:/work" -w /work debian:trixie-slim bash
apt-get update && apt-get install -y xorriso cpio gzip curl ca-certificates gnupg whois
```

**1. Download and verify Debian.**

```sh
mkdir -p out/cache && cd out/cache
URL=https://cdimage.debian.org/debian-cd/current/amd64/iso-cd
curl -fL -O "$URL/SHA512SUMS" -O "$URL/SHA512SUMS.sign"
curl -fsSL 'https://keyring.debian.org/pks/lookup?op=get&options=mr&search=0xDF9B9C49EAA9298432589D76DA87E80D6294BE9B' \
  | sed -n '/BEGIN PGP/,/END PGP/p' | gpg --import
gpg --verify SHA512SUMS.sign SHA512SUMS
#   must say "Good signature from Debian CD signing key"
#   with fingerprint DF9B 9C49 EAA9 2984 3258  9D76 DA87 E80D 6294 BE9B
ISO=$(grep -oE 'debian-[0-9.]+-amd64-netinst\.iso' SHA512SUMS | head -n1)
curl -fL -O "$URL/$ISO"
grep " $ISO\$" SHA512SUMS | sha512sum -c -     # must print: OK
cd ../..
```

**2. Hash the admin password.** Copy the output, which starts with `$6$`.

```sh
mkpasswd -m sha-512
```

**3. Stage the payload.** Use your own values.

```sh
mkdir -p out/stage/xgw/config
tar --exclude=./.git --exclude=./out --exclude=./config.env -cf - . \
  | tar -C out/stage/xgw -xf -

cat > out/stage/xgw/config/gateway.env <<'EOF'
GW_HOSTNAME=xray-gw
GW_DOMAIN=lan
GW_ADMIN_USER=gwadmin
GW_IP=192.168.1.2
GW_NETMASK=255.255.255.0
GW_ROUTER=192.168.1.1
GW_DNS="1.1.1.1 9.9.9.9"
GW_TIMEZONE=Etc/UTC
GW_REBOOT_TIME=04:00
EOF

# Paste your PUBLIC key (the contents of ~/.ssh/id_ed25519.pub):
echo 'ssh-ed25519 AAAA... you@laptop' > out/stage/xgw/config/authorized_keys

cp os/installer/preseed.cfg.tpl out/stage/preseed.cfg
```

Next, edit `out/stage/preseed.cfg` and replace every `@@GW_...@@`
placeholder with your values. `@@GW_ADMIN_PASSWORD_HASH@@` gets the hash from
step 2. When you're done, this must print nothing:

```sh
grep -n '@@GW_' out/stage/preseed.cfg
```

Then fix the permissions:

```sh
find out/stage -type d -exec chmod 755 {} +
find out/stage -type f -exec chmod 644 {} +
find out/stage -name '*.sh' -exec chmod 755 {} +
```

**4. Append the payload to the installer initrd.**

```sh
W=$(mktemp -d)
xorriso -osirrox on -indev "out/cache/$ISO" -extract /install.amd/initrd.gz "$W/initrd.gz"
(cd out/stage && find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort \
  | cpio -o -H newc -R 0:0) | gzip -9 > "$W/payload.gz"
cat "$W/initrd.gz" "$W/payload.gz" > "$W/initrd-new.gz"
```

**5. Create the log partition image.**

```sh
apt-get install -y dosfstools mtools
mkfs.fat -F 16 -n XGWLOGS -C "$W/logs.img" 32768
echo "xray-gateway installer logs" > "$W/README.txt"
mcopy -i "$W/logs.img" "$W/README.txt" ::README.txt
mcopy -i "$W/logs.img" os/installer/windows/boot-usb-from-windows.ps1 \
  os/installer/windows/boot-usb-from-windows.cmd ::
```

**6. Repack the ISO.**

```sh
xorriso -indev "out/cache/$ISO" -outdev out/xray-gateway-installer.iso \
  -map "$W/initrd-new.gz" /install.amd/initrd.gz \
  -map os/installer/grub.cfg /boot/grub/grub.cfg \
  -map os/installer/isolinux.cfg /isolinux/isolinux.cfg \
  -boot_image any replay \
  -boot_image isolinux partition_entry=off \
  -boot_image isolinux partition_entry=gpt_basdat \
  -append_partition 3 0x0e "$W/logs.img"
exit   # leave the container
```

The two `partition_entry` lines drop the Apple Partition Map so macOS can
see `XGWLOGS`. `-append_partition` adds the log partition after the ISO
data.

On Linux, files the container created belong to root. Fix that with
`sudo chown -R "$USER" out`.

## Writing the USB stick by hand

Identify the stick carefully. Writing to the wrong disk destroys its data.

**macOS**

```sh
diskutil list external physical          # find the stick by size/name, e.g. /dev/disk4
diskutil unmountDisk /dev/disk4
sudo dd if=out/xray-gateway-installer.iso of=/dev/rdisk4 bs=4m status=progress
sync && diskutil eject /dev/disk4
```

Use `rdisk` (the raw device), not `disk`; it's much faster. If macOS then
says the disk isn't readable, click **Ignore**.

**Linux**

```sh
lsblk -o NAME,SIZE,TRAN,MODEL            # the stick has TRAN=usb, e.g. sdb
sudo umount /dev/sdb?* 2>/dev/null
sudo dd if=out/xray-gateway-installer.iso of=/dev/sdb bs=4M conv=fsync status=progress
```

Use the whole disk (`/dev/sdb`), not a partition (`/dev/sdb1`).

**Windows or anything else:** use [balenaEtcher](https://etcher.balena.io/),
or [Rufus](https://rufus.ie/) in **"DD Image" mode**. Rufus's default ISO
mode rebuilds the stick and may break the boot setup.

## After the install

```sh
ssh gwadmin@xray-gw.local                      # or ssh gwadmin@192.168.1.2
sudo cat /var/log/xray-gateway-install.log     # output of the setup step
sudo nft list ruleset                          # firewall + NAT
sysctl net.ipv4.ip_forward                     # should be 1
systemctl list-timers 'apt-*'                  # automatic updates scheduled
systemd-analyze cat-config systemd/logind.conf | grep HandlePowerKey   # = poweroff
```

**Re-applying configuration.** `install.sh` is idempotent: running it again
changes only what differs. After changing the repo:

```sh
rsync -a --delete --exclude .git --exclude out --exclude config.env \
    ./ <user>@<GW_IP>:/tmp/xray-gateway/
ssh <user>@<GW_IP> 'sudo rsync -a --delete /tmp/xray-gateway/ /opt/xray-gateway/ \
    && sudo /opt/xray-gateway/install.sh'
```

## Power and shutdown

- **To turn the gateway off, press the power button once, briefly.** It
  shuts down cleanly, usually within a few seconds and at most about
  30 seconds. If an automatic update is running, shutdown waits until it
  finishes.
- **Don't hold the button down.** Holding it for about 4 seconds is the
  firmware's forced power-off, the same as pulling the plug.
- **Power cuts are survivable:**
  - ext4's journal keeps the filesystem consistent.
  - At boot, any filesystem errors are repaired automatically
    (`fsck.repair=yes`), without waiting for someone at a console.
  - Packages an interrupted update left half-installed are finished
    (`xray-gateway-dpkg-recover.service`).
  - After a kernel panic, the PC reboots by itself.
- **Recommended firmware (BIOS/UEFI) setting:** set "Restore on AC power
  loss" (also called "AC Power Recovery" or "After Power Failure") to
  **Power On**. The gateway then comes back by itself after a power outage.
- **Why not a read-only root filesystem?** It would block the automatic
  security updates, which have to write to the system. See
  [os/README.md](os/README.md#why-not-a-read-only-root-filesystem).

## Troubleshooting

| Symptom | Likely cause and fix |
|---------|----------------------|
| `cannot talk to Docker` | Start Docker Desktop. On Linux, run `sudo usermod -aG docker $USER` and log in again. |
| Key download or signature check fails | Usually a network or proxy problem. Retry. As a last resort, `XGW_SKIP_GPG=1 ./os/build-iso.sh` still checks the SHA512 over HTTPS, but it is less safe. |
| `flash-usb.sh` finds no disks | The stick must be on USB. SD-card readers and Thunderbolt enclosures are not offered. Run `./os/flash-usb.sh --list`, or [write it by hand](#writing-the-usb-stick-by-hand). |
| No screen fits the mini PC | If Windows is still on it, boot the stick from Windows: see [No screen at all? Start from Windows](#no-screen-at-all-start-from-windows). |
| Mini PC doesn't boot the stick | Pick the stick in the firmware's boot menu. Prefer the "UEFI: …" entry. If it's still ignored, try turning off Secure Boot, or switch between UEFI and Legacy/CSM mode. |
| Installer stops and asks a question | Something in the preseed didn't fit this machine. Read `installer-syslog.txt` on the stick's `XGWLOGS` volume (see [Following the install without a screen](#following-the-install-without-a-screen)), or connect a screen, where the question shows the cause and Alt+F4 shows the log. **Network questions:** the cable is unplugged, `GW_IP`/`GW_ROUTER` is wrong, or the network card needs firmware. **Disk questions:** no internal disk was found. |
| `status.txt` says `FAILED` / "Execution of preseeded command failed" | `install.sh` failed. Its output is in `xray-gateway-install.txt` on the stick. Debian itself is installed. Power off, remove the stick, boot, log in at the console with your admin user and password, fix the problem and run `sudo /opt/xray-gateway/install.sh`. |
| No `XGWLOGS` volume when the stick is plugged in | The stick was written with an older ISO, or with a tool that rewrites it (Rufus ISO mode). Rebuild and write it with `flash-usb.sh` or `dd`. |
| Can't SSH in after the install | Check that the PC is powered on and that `ping <GW_IP>` works. Make sure **`GW_IP` is outside the router's DHCP pool**, or another device may take the same address. Connect with the key you configured, e.g. `ssh -i ~/.ssh/id_ed25519 …`. As a fallback, log in at the console with your password. |
| `xray-gw.local` doesn't resolve | Use the IP to connect in the meantime. **Wi-Fi:** many routers block multicast between Wi-Fi and wired devices. Turn off "AP/client isolation" and "multicast/IGMP snooping" or "multicast enhancement" on the router. **Client support:** macOS, iOS, Linux (with `libnss-mdns`) and Windows 10+ resolve `.local` names. Android support varies by app. **Name clash:** if another device already uses the name, Avahi renames the gateway to `xray-gw-2.local` (`journalctl -u avahi-daemon` shows this). |
| Power button does nothing | Run `journalctl -b -u systemd-logind \| grep -i power` over SSH. If no "Power key pressed" line appears, check the firmware for a power-button setting. As a fallback, run `sudo poweroff` over SSH. |
| Gateway doesn't come back after a power outage | Set "Restore on AC power loss" to **Power On** in the firmware. See [Power and shutdown](#power-and-shutdown). |
| PC reinstalls itself on every boot | The stick is still plugged in and comes first in the boot order. Remove it. |

## Router setup

- **Reserve `GW_IP` outside the router's DHCP pool**, for example by making
  the pool .100–.200 and using .2 for the gateway.
- The router's DHCP server must let you set the **default gateway** (DHCP
  option 3) to something other than itself. Many stock firmwares can't. If
  yours can't, the plan is to turn off the router's DHCP and run DHCP on the
  mini PC instead (planned module).
- For `<hostname>.local` names to work over Wi-Fi, the router must pass
  multicast between Wi-Fi and wired devices, with AP/client isolation off.
- **Turn off IPv6 on the router's LAN side.** The gateway never routes IPv6.
  If the router hands out IPv6 itself, clients send IPv6 straight to it and
  bypass the gateway entirely.

## Layout

Each top-level folder is one module that owns one concern.

```
config.env.example   build-time settings (copy to config.env, gitignored)
install.sh           runs on the gateway: applies modules in order (idempotent)
lib/common.sh        shared bash helpers for on-gateway scripts
os/                  core OS: unattended installer ISO + base provisioning
  build-iso.sh       (your computer) builds out/xray-gateway-installer.iso via Docker
  flash-usb.sh       (your computer, macOS/Linux) writes the ISO to a USB stick
  installer/         preseed template, boot menus, disk picker, USB log writer,
                     ISO repack, Dockerfile
    windows/         copied to the stick: boots it once from Windows (no screen)
  provision.sh       (gateway) SSH, auto-updates, sysctl, forwarding, firewall
  files/             config files installed by provision.sh
```

On the gateway, the repo lives in `/opt/xray-gateway` and per-device settings
are in `/etc/xray-gateway/`.
