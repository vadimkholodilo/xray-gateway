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

## Layout

Each top-level folder is one module that owns one concern.

```
config.env.example   build-time settings (copy to config.env, gitignored)
install.sh           runs on the gateway: applies modules in order (idempotent)
lib/common.sh        shared bash helpers for on-gateway scripts
os/                  core OS: unattended installer ISO + base provisioning
  build-iso.sh       (your computer) builds out/xray-gateway-installer.iso
  flash-usb.sh       (macOS) writes the ISO to a USB stick and verifies it
  installer/         preseed template, disk picker, boot menus, ISO repack
  provision.sh       (gateway) SSH, auto-updates, sysctl, forwarding, firewall
  files/             config files installed by provision.sh
```

On the gateway the repo lives in `/opt/xray-gateway` and per-device settings
in `/etc/xray-gateway/`.

## Quick start

Needs Docker (macOS) or a Linux host with `xorriso cpio curl gpg`.

```sh
cp config.env.example config.env
$EDITOR config.env           # IP, router, SSH key, user
./os/build-iso.sh            # prompts for the admin password if no hash set
```

Write the ISO to a USB stick. On macOS run `./os/flash-usb.sh`, which offers
only external USB disks, makes you type the disk id to confirm, and verifies
the stick afterwards. On Linux use
`sudo dd if=out/xray-gateway-installer.iso of=/dev/sdX bs=4M conv=fsync status=progress`.
Boot the mini PC from the stick and wait. The install **erases the mini PC's internal disk** and then
**powers off**. Remove the stick, power on, then connect with
`ssh <user>@<GW_IP>`.

See [os/README.md](os/README.md) for details and safety notes.

## Re-applying configuration

After changing the repo, copy it to the box and re-run:

```sh
rsync -a --delete --exclude .git --exclude out --exclude config.env \
    ./ <user>@<GW_IP>:/tmp/xray-gateway/
ssh <user>@<GW_IP> 'sudo rsync -a --delete /tmp/xray-gateway/ /opt/xray-gateway/ \
    && sudo /opt/xray-gateway/install.sh'
```

## Router compatibility

The router's DHCP server must let you set the **default gateway** (DHCP
option 3) to something other than itself. Many stock firmwares can't do that.
If yours can't, the plan is to switch off the router's DHCP and run DHCP on
the mini PC instead (planned module).

**Turn off IPv6 on the router's LAN side.** The gateway never routes IPv6, but
if the router hands out IPv6 itself, clients send IPv6 traffic straight to the
router and bypass the gateway entirely.
