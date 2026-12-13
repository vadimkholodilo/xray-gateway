# CLAUDE.md

Guidance for Claude Code working in this repo.

## What this is

Scripts that turn a cheap x86 mini PC into a headless Debian Xray VPN gateway
on a home LAN. The mini PC has a static IP and uses the router as its own
upstream. The router's DHCP advertises the mini PC as clients' default
gateway. Read `README.md` for the topology and roadmap.

## Principles

- **Fully unattended.** Insert the USB stick and the box installs itself.
  After that it is managed only over SSH and updates itself. Never add steps
  that need a screen, a keyboard or interactive prompts on the gateway.
- **Safe defaults.** Key-only SSH, root locked, default-deny firewall,
  automatic security updates. Never weaken these silently. If a change must
  relax one, say so explicitly and document it in the module README.
- **Step by step.** The user builds this incrementally. Do one module or step
  at a time and keep changes small and reviewable. Don't scaffold future
  modules ahead of time.
- **Bash first, Python only when needed** (for example, the web UI).
- **Usable by as many people as possible.**
  - The ISO build always runs in Docker on every OS. Host requirements stay
    at bash, tar, git and Docker. Don't add native or Homebrew build paths;
    this was decided deliberately.
  - `flash-usb.sh` detects macOS or Linux and needs no extra packages.
  - Everything must also work from a downloaded ZIP (no `.git`).
- **Documented well enough to do by hand.** `README.md` explains every stage
  and has manual equivalents ("Building by hand", "Writing the USB stick by
  hand", "Troubleshooting"). When you change build, flash or install
  behavior, update those sections in the same change.

## Layout and module contract

Each top-level folder is a module that owns one concern (`os/`, later
`xray/`, `web/`, ...). A module has:

- `<module>/provision.sh`: runs **on the gateway** as root via
  `/opt/xray-gateway/install.sh`. It must be **idempotent**, because it runs
  once from the installer chroot and again whenever someone re-runs
  `install.sh` over SSH.
- `<module>/files/`: static config files it installs.
- `<module>/README.md`: what it configures and why.

To add a module, append it to `MODULES=(...)` in `install.sh`, in order.
Modules that change settings rely on `os/` running first.

Shared helpers are in `lib/common.sh`: `log/step/warn/die`, `load_config`,
`apt_install`, `install_file`, `write_file`, `in_chroot`, `svc`,
`lan_cidr`/`ipv4_to_int`/`int_to_ipv4`. Use `svc`
rather than `systemctl` for start/restart/reload, because the installer
chroot has no running systemd. `svc` skips those actions there, while
enable/disable still work.

Per-device settings come from `/etc/xray-gateway/gateway.env` (`GW_*`
variables). The build writes it from `config.env`. To add a setting, update
`config.env.example`, add the validation and the `gateway.env` list in
`os/build-iso.sh`, and add it to `render()` if the preseed uses it.

Extension points other modules should use rather than editing `os/` files:

- Firewall: drop `/etc/nftables.d/NN-<module>.nft` with
  `add rule inet filter <chain> ...`. `os` renders
  `10-os-base.nft` from `files/nftables/10-os-base.nft.tpl`. It defines
  `inet filter` (input and forward default to drop; input allows SSH, ICMP
  and mDNS from the LAN; forward allows LAN → non-LAN IPv4 and drops all
  IPv6) and `ip nat` (masquerades LAN → non-LAN).
  `lan_cidr` in `lib/common.sh` gives the subnet.
- sysctl: `/etc/sysctl.d/NN-xray-gateway-<module>.conf`.
- SSH: don't touch it; `os/` owns it.

## Where code runs

| Script | Runs on | Shell constraints |
|--------|---------|-------------------|
| `os/build-iso.sh` | user's machine (macOS/Linux) | **bash 3.2 compatible** (no assoc arrays, `mapfile`, `${x,,}`); BSD and GNU tools; all heavy lifting goes through `docker run` |
| `os/flash-usb.sh` | user's machine (macOS/Linux) | bash 3.2; platform code only inside its `case $(uname -s)` layer (`os_*` functions) |
| `os/installer/repack-iso.sh` | inside the Docker builder image (Debian) | bash, GNU tools |
| `os/installer/select-disk.sh`, `os/installer/usb-log.sh` | debian-installer | **busybox ash, POSIX sh only**, no awk, no `logger` |
| `install.sh`, `*/provision.sh`, `lib/` | the gateway (Debian stable) | bash 5 |

## Checks before finishing a change

- `docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x install.sh lib/common.sh os/*.sh os/installer/*.sh`
  must be clean.
- `os/flash-usb.sh` erases disks. Never run it without `--list` unless the
  user explicitly asks, and never weaken its disk filtering or confirmation
  prompts.
- For installer changes, build an ISO with a throwaway config
  (`./os/build-iso.sh /path/to/test.env`). Then run a full install in QEMU
  inside Docker (x86 emulation works on Apple Silicon, just slowly):
  - **Network:** set `GW_IP=10.0.2.15`, `GW_ROUTER=10.0.2.2` and
    `GW_DNS=10.0.2.3` so the QEMU user network matches.
  - **Hardware:** OVMF firmware, the ISO as a `usb-storage` device, the disk
    as `nvme`.
  - **Watching:** take screendumps through the QEMU monitor.
  - **Afterwards:** read `XGWLOGS` with `mcopy -i usb.img@@<offset>`. Boot
    the disk with `hostfwd` to port 22, check over SSH, then send
    `system_powerdown` to test the power button. If you changed build steps, also run the README's
  "Building by hand" commands in a container and check that they still
  produce a working ISO.
- For `flash-usb.sh` changes, test the Linux disk filter with stub
  `lsblk`/`findmnt` scripts in a container: a USB stick, a USB disk holding
  `/` through LVM, and an internal NVMe. Only the stick may be offered.
- For firewall or forwarding changes, re-test on a mock LAN in Docker:
  client → gateway container (load the rendered ruleset) → router container
  → server on a second network. The server must see the gateway's IP as the
  source.
- Never commit `config.env` or `out/`. They contain the password hash and
  network details.

## Gotchas

- In sshd, the first value wins. Hardening lives in
  `sshd_config.d/10-xray-gateway.conf`, so overrides must sort before it.
- `send_redirects` must stay 0. On a one-NIC gateway, ICMP redirects would
  tell clients to bypass the gateway.
- Masquerade is required, not optional. With one network port, replies
  would otherwise skip the gateway and conntrack would drop flows as
  invalid. This was verified in Docker.
- IPv6 is never forwarded. If the router hands out IPv6, clients bypass the
  gateway, so the docs tell the user to turn IPv6 off on the router's LAN
  side.
- Until `xray/` adds a kill switch, forwarded traffic leaves unencrypted.
- There is deliberately no read-only root. It conflicts with
  unattended-upgrades; see os/README.md, "Why not a read-only root
  filesystem?". Power-loss safety comes from:
  - the power button shutdown (logind);
  - the `unattended-upgrades` shutdown hook;
  - `fsck.repair=yes` and `panic=10` on the GRUB command line;
  - `xray-gateway-dpkg-recover.service`.

  Don't remove these. Any new service must stop quickly, within the
  30 s `DefaultTimeoutStopSec`, or set its own timeout.
- mDNS (Avahi) announces only the hostname. Don't turn on the reflector or
  add service announcements without a reason. Docs refer to the gateway as
  `<GW_HOSTNAME>.local` first and the IP second.
- Headless install feedback has two parts:
  - **Beep:** GRUB `play` and a BEL in isolinux.
  - **Logs:** the `XGWLOGS` FAT16 partition, written by `usb-log.sh`.

  Speakup (installer speech) was tried and dropped at the user's request.
  If it comes back, preseed `d-i espeakup/card`. Without it, the speech
  script waits forever for Enter on machines with 0 or 2+ sound cards.

  Rules for keeping them working:
  - **Keep the APM removal in `repack-iso.sh`.** macOS prefers the Apple
    Partition Map, and with it present the log partition is hidden on Macs.
  - **Keep `late_command`'s structure.** It must call `usb-log.sh finish` on
    both success and failure, and still exit with install.sh's code.
- The installer powers off on purpose. Don't change it to reboot, because a
  reboot with the stick still in could start a reinstall loop.
