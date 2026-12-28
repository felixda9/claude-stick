#!/bin/bash
# Build the Claude Stick SD card image from Raspberry Pi OS Lite (32-bit).
# Run as root on Linux/WSL:
#   [COUNTRY=CA] [WIFI=home.nmconnection] build.sh BASE_IMG OUT_IMG SSH_PUBKEY_FILE CONSOLE_PASSWORD_FILE
set -euo pipefail
base=$1 out=$2 pubkey=$3 pwfile=$4
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
loop=

cleanup() {
    mountpoint -q "$work/r/boot/firmware" && umount "$work/r/boot/firmware"
    mountpoint -q "$work/r" && umount "$work/r"
    [ -n "$loop" ] && losetup -d "$loop"
    rm -rf --one-file-system "$work"
}
trap cleanup EXIT

cp --sparse=always "$base" "$out"
loop=$(losetup -fP --show "$out")
for _ in $(seq 20); do [ -b "${loop}p2" ] && break; sleep 0.2; done
mkdir "$work/r"
mount "${loop}p2" "$work/r"
mount "${loop}p1" "$work/r/boot/firmware"
r=$work/r
sd=$r/etc/systemd/system

# put SRC DEST MODE: install with Unix line endings, whatever the Windows checkout did
put() { mkdir -p "$(dirname "$r$2")"; tr -d '\r' < "$1" > "$r$2"; chmod "$3" "$r$2"; chown 0:0 "$r$2"; }
enable() { mkdir -p "$sd/$2.wants"; ln -sf "${3:-/usr/lib/systemd/system/$1}" "$sd/$2.wants/$1"; }

# Kernel: 6.18.65, the one in the base image, crashes on the Pi Zero W (raspberrypi/linux#7851)
kver=6.18.60+rpt-rpi-v6
curl -fsSL -o "$work/kernel.deb" "https://archive.raspberrypi.com/debian/pool/main/l/linux/linux-image-${kver}_6.18.60-1+rpt1_armhf.deb"
echo "21654c9b6c3474c10fbe04a5904d88225b77bb37d5657c6700fd4952743aa344  $work/kernel.deb" | sha256sum -c --quiet
dpkg-deb -x "$work/kernel.deb" "$work/k"
cp -a "$work/k/usr/lib/modules/$kver" "$r/usr/lib/modules/"
depmod -b "$r" "$kver"
fw=$r/boot/firmware/k61860
mkdir -p "$fw/overlays"
cp "$work/k/boot/vmlinuz-$kver" "$fw/kernel.img"
cp "$work/k/usr/lib/linux-image-$kver"/bcm2708*.dtb "$fw/"
cp "$work/k/usr/lib/linux-image-$kver"/overlays/* "$fw/overlays/"

# Start faster: no initramfs, no swap file, and login without waiting for Wi-Fi
sed -i 's/^auto_initramfs=1/auto_initramfs=0/' "$r/boot/firmware/config.txt"
sed -i '1s/ resize\b//; 1s/$/ panic=10/' "$r/boot/firmware/cmdline.txt"
mkdir -p "$r/etc/rpi/swap.conf.d"
printf '[Main]\nMechanism=zram\n' > "$r/etc/rpi/swap.conf.d/50-stick.conf"
sed '/^After=/d' "$r/usr/lib/systemd/system/ssh.service" > "$sd/ssh.service"
for u in bluetooth udisks2 e2scrub_reap keyboard-setup console-setup sshswitch NetworkManager-wait-online \
         cloud-config cloud-final cloud-init-local cloud-init-main cloud-init-network; do
    rm -f "$sd"/*.wants/$u.service
done
rm -f "$sd"/*.wants/cloud-init-hotplugd.socket "$sd"/timers.target.wants/{e2scrub_all,man-db}.timer

# The initramfs used to enlarge the partition on first boot
cat > "$sd/stick-grow.service" <<'EOF'
[Unit]
Description=Use the whole SD card
DefaultDependencies=no
ConditionFirstBoot=yes
After=systemd-remount-fs.service
Before=systemd-growfs-root.service

[Service]
Type=oneshot
ExecStart=-/usr/bin/growpart /dev/mmcblk0 2
EOF
enable stick-grow.service sysinit.target /etc/systemd/system/stick-grow.service

# USB port in device mode. stick-gadget loads the driver itself, once it is ready to answer.
printf '\n# Claude Stick: use the USB port as a device\ndtoverlay=dwc2,dr_mode=peripheral\n\nos_prefix=k61860/\n' >> "$r/boot/firmware/config.txt"
sed -i '1s/$/ modprobe.blacklist=dwc2/' "$r/boot/firmware/cmdline.txt"

put "$here/pi/stick-gadget" /usr/local/sbin/stick-gadget 755
put "$here/pi/stick-gadget.service" /etc/systemd/system/stick-gadget.service 644
enable stick-gadget.service sysinit.target /etc/systemd/system/stick-gadget.service
put "$here/pi/stickd" /usr/local/sbin/stickd 755
put "$here/pi/stick-mcp" /usr/local/bin/stick-mcp 755
put "$here/pi/stick-tailscale" /usr/local/bin/stick-tailscale 755
put "$here/pi/stickd.service" /etc/systemd/system/stickd.service 644
put "$here/target/helper.ps1" /usr/local/share/claude-stick/helper.ps1 644
enable stickd.service multi-user.target /etc/systemd/system/stickd.service

# USB network: fixed address and DHCP, but no router or DNS so the target keeps its own
mkdir -p "$r/etc/systemd/network" "$r/etc/NetworkManager/conf.d"
cat > "$r/etc/systemd/network/10-usb0.network" <<'EOF'
[Match]
Name=usb0

[Link]
RequiredForOnline=no

[Network]
Address=10.55.0.1/24
DHCPServer=yes
ConfigureWithoutCarrier=yes
IPv6AcceptRA=no

[DHCPServer]
PoolOffset=10
PoolSize=20
EmitDNS=no
EmitRouter=no
EOF
printf '[keyfile]\nunmanaged-devices=interface-name:usb0\n' > "$r/etc/NetworkManager/conf.d/10-usb0.conf"
enable systemd-networkd.service multi-user.target

# Access: root by key only over SSH, and a random password on the USB serial console
echo claudestick > "$r/etc/hostname"
sed -i '/^127\.0\.1\.1/d' "$r/etc/hosts"
printf '127.0.1.1\tclaudestick\n' >> "$r/etc/hosts"
install -d -m 700 -o 0 -g 0 "$r/root/.ssh"
tr -d '\r' < "$pubkey" > "$r/root/.ssh/authorized_keys"
chmod 600 "$r/root/.ssh/authorized_keys"
hash=$(tr -d '\r\n' < "$pwfile" | openssl passwd -6 -stdin)
sed -i "s|^root:[^:]*:|root:$hash:|" "$r/etc/shadow"
rm -f "$r/etc/ssh/sshd_config.d/rename_user.conf"
printf 'PermitRootLogin prohibit-password\nPasswordAuthentication no\n' > "$r/etc/ssh/sshd_config.d/00-stick.conf"
enable ssh.service multi-user.target /etc/systemd/system/ssh.service
enable serial-getty@ttyGS0.service getty.target /usr/lib/systemd/system/serial-getty@.service

# Wi-Fi: the radio stays off until a country is set
if [ -n "${COUNTRY:-}" ]; then
    sed -i "1s/\$/ cfg80211.ieee80211_regdom=$COUNTRY/" "$r/boot/firmware/cmdline.txt"
    sed -i 's/^WirelessEnabled=.*/WirelessEnabled=true/' "$r/var/lib/NetworkManager/NetworkManager.state"
fi
if [ -n "${WIFI:-}" ]; then
    put "$WIFI" "/etc/NetworkManager/system-connections/$(basename "$WIFI")" 600
fi

# Everything is configured here, so skip the first-boot wizards and background updates
touch "$r/etc/cloud/cloud-init.disabled"
rm -f "$sd/multi-user.target.wants/userconfig.service" \
      "$sd/multi-user.target.wants/rpi-eeprom-update.service" \
      "$sd/timers.target.wants/apt-daily.timer" \
      "$sd/timers.target.wants/apt-daily-upgrade.timer"

cp "$r/boot/firmware/cmdline.txt" "$fw/"

echo "--- result"
tail -4 "$r/boot/firmware/config.txt"; cat "$r/boot/firmware/cmdline.txt"
ls -l "$r/usr/local/sbin" "$sd/multi-user.target.wants" "$sd/getty.target.wants"
sync
