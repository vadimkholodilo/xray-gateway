#### xray-gateway: unattended Debian install.
#### Template — os/build-iso.sh fills the GW_ placeholders from config.env
#### and embeds the result as /preseed.cfg in the installer initrd, so it is
#### read before any question is asked (including locale and network).

### Headless diagnostics
# Copy installer logs to the XGWLOGS partition on the USB stick every 10 s
# (os/installer/usb-log.sh), so a stuck install can be read on a laptop.
d-i preseed/early_command string sh /xgw/os/installer/usb-log.sh start

### Localization
d-i debian-installer/locale string @@GW_LOCALE@@
d-i localechooser/supported-locales multiselect @@GW_LOCALE@@
d-i keyboard-configuration/xkb-keymap select @@GW_KEYMAP@@

### Network: static address, no DHCP. The router is the gateway's upstream.
d-i netcfg/enable boolean true
d-i netcfg/choose_interface select auto
d-i netcfg/link_wait_timeout string 20
d-i netcfg/disable_autoconfig boolean true
d-i netcfg/get_ipaddress string @@GW_IP@@
d-i netcfg/get_netmask string @@GW_NETMASK@@
d-i netcfg/get_gateway string @@GW_ROUTER@@
d-i netcfg/get_nameservers string @@GW_DNS@@
d-i netcfg/confirm_static boolean true
d-i netcfg/get_hostname string @@GW_HOSTNAME@@
d-i netcfg/get_domain string @@GW_DOMAIN@@
d-i netcfg/hostname string @@GW_HOSTNAME@@
d-i netcfg/wireless_wep string
# Cheap mini PCs often need non-free firmware for NIC/Wi-Fi.
d-i hw-detect/load_firmware boolean true

### Mirror (packages are signature-checked by apt; HTTPS adds privacy)
d-i mirror/country string manual
d-i mirror/protocol string https
d-i mirror/https/hostname string deb.debian.org
d-i mirror/https/directory string /debian
d-i mirror/https/proxy string

### Accounts: root locked, admin user gets sudo
d-i passwd/root-login boolean false
d-i passwd/user-fullname string Gateway administrator
d-i passwd/username string @@GW_ADMIN_USER@@
d-i passwd/user-password-crypted password @@GW_ADMIN_PASSWORD_HASH@@
d-i user-setup/encrypt-home boolean false

### Clock
d-i clock-setup/utc boolean true
d-i time/zone string @@GW_TIMEZONE@@
d-i clock-setup/ntp boolean true

### Partitioning: wipe the internal disk, single root + swap.
# select-disk.sh picks the internal disk so the USB stick is never chosen.
d-i partman/early_command string sh /xgw/os/installer/select-disk.sh
d-i partman-auto/method string regular
d-i partman-auto/choose_recipe select atomic
d-i partman-lvm/device_remove_lvm boolean true
d-i partman-md/device_remove_md boolean true
d-i partman-lvm/confirm boolean true
d-i partman-lvm/confirm_nooverwrite boolean true
d-i partman-efi/non_efi_system boolean true
d-i partman-partitioning/choose_label select gpt
d-i partman-partitioning/default_label string gpt
d-i partman-partitioning/confirm_write_new_label boolean true
d-i partman/choose_partition select finish
d-i partman/confirm boolean true
d-i partman/confirm_nooverwrite boolean true
d-i partman/mount_style select uuid

### Base system and apt
d-i base-installer/kernel/image string linux-image-amd64
d-i apt-setup/cdrom/set-first boolean false
d-i apt-setup/disable-cdrom-entries boolean true
d-i apt-setup/non-free-firmware boolean true
d-i apt-setup/contrib boolean false
d-i apt-setup/non-free boolean false
d-i apt-setup/services-select multiselect security, updates

### Packages: minimal system + SSH. Modules install the rest.
tasksel tasksel/first multiselect ssh-server
d-i pkgsel/include string openssh-server sudo unattended-upgrades apt-listchanges needrestart nftables ca-certificates curl
d-i pkgsel/upgrade select full-upgrade
popularity-contest popularity-contest/participate boolean false

### Boot loader
d-i grub-installer/only_debian boolean true
d-i grub-installer/with_other_os boolean false
# Also install to the removable EFI path: cheap UEFI firmware often forgets
# NVRAM boot entries.
d-i grub-installer/force-efi-extra-removable boolean true
# Overridden by select-disk.sh with the chosen disk.
d-i grub-installer/bootdev string default

### Hand over to the repo's own provisioning (see /install.sh)
# The result (SUCCESS / FAILED) and final logs are written to the USB stick.
d-i preseed/late_command string \
    cp -a /xgw /target/opt/xray-gateway && \
    in-target /bin/sh -c 'GW_INSTALLER=1 /bin/bash /opt/xray-gateway/install.sh >/var/log/xray-gateway-install.log 2>&1'; \
    rc=$?; \
    if [ $rc -eq 0 ]; then res=SUCCESS; else res="FAILED (install.sh exit code $rc)"; fi; \
    sh /xgw/os/installer/usb-log.sh finish "$res"; \
    exit $rc

### Finish: power OFF, not reboot. With the USB stick still inserted a reboot
### could start the installer again and wipe the fresh system.
d-i finish-install/reboot_in_progress note
d-i debian-installer/exit/poweroff boolean true
