#!/bin/bash
# Build the Claude Stick SD card image from Raspberry Pi OS Lite (32-bit). Run as root on Linux/WSL:
#   build.sh BASE_IMG OUT_IMG
# The image is the same for everyone: no keys, passwords or networks. The stick pairs with the first
# laptop it is plugged into. Build the helpers first: target/unix/build.sh target/unix/out
set -euo pipefail
base=$1 out=$2
here=$(cd "$(dirname "$0")/.." && pwd)
ls "$here"/target/unix/out/helper-linux-amd64 > /dev/null
work=$(mktemp -d)
loop=

cleanup() {
    mountpoint -q "$work/r/boot/firmware" && umount "$work/r/boot/firmware"
    mountpoint -q "$work/r" && umount "$work/r"
    [ -z "$loop" ] || losetup -d "$loop"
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
fw=$r/boot/firmware
sd=$r/etc/systemd/system

# A kernel that works on the Pi Zero W, instead of the four in the base image
kver=6.12.119+rpt-rpi-v6
deb=${KERNEL_DEB:-$work/kernel.deb}
[ -s "$deb" ] || curl -fsSL -o "$deb" "https://archive.raspberrypi.com/debian/pool/main/l/linux/linux-image-${kver}_6.12.119-1+rpt1_armhf.deb"
echo "26663b53c5c44c8fa95197175a327e1b0c00c165e52b2a6cf6ea78590001f698  $deb" | sha256sum -c --quiet
dpkg-deb -x "$deb" "$work/k"
rm -rf "$r"/usr/lib/modules/*
cp -a "$work/k/lib/modules/$kver" "$r/usr/lib/modules/"
depmod -b "$r" "$kver"
rm -rf "$fw"/{kernel*.img,initramfs*,*.dtb,overlays,start4*,fixup4*,user-data,meta-data,network-config}
rm -f "$r"/boot/{vmlinuz,initrd.img,System.map,config}-*
mkdir -p "$fw/k612/overlays"
cp "$work/k/boot/vmlinuz-$kver" "$fw/k612/kernel.img"
cp "$work"/k/usr/lib/linux-image-"$kver"/bcm2708*.dtb "$fw/k612/"
cp "$work"/k/usr/lib/linux-image-"$kver"/overlays/* "$fw/k612/overlays/"

# Start settings. stick-init keeps the card read-only, and stick-gadget loads the USB driver itself.
tr -d '\r' < "$here/pi/config.txt" > "$fw/config.txt"
root=$(grep -o 'root=[^ ]*' "$fw/cmdline.txt")
echo "console=serial0,115200 console=tty1 $root rootfstype=ext4 fsck.repair=yes rootwait modprobe.blacklist=dwc2 panic=10 oops=panic" \
     "module_blacklist=bcm2835_codec,bcm2835_v4l2,bcm2835_isp,snd_bcm2835 init=/usr/local/sbin/stick-init quiet" > "$fw/k612/cmdline.txt"
rm "$fw/cmdline.txt"

bash "$here/pi/install.sh" "$r"

# Faster start: no swap file, and login without waiting for Wi-Fi
mkdir -p "$r/etc/rpi/swap.conf.d"
printf '[Main]\nMechanism=zram\n' > "$r/etc/rpi/swap.conf.d/50-stick.conf"
sed '/^After=/d' "$r/usr/lib/systemd/system/ssh.service" > "$sd/ssh.service"
mkdir -p "$sd/multi-user.target.wants" "$sd/getty.target.wants"
ln -sf /etc/systemd/system/ssh.service "$sd/multi-user.target.wants/ssh.service"
ln -sf /usr/lib/systemd/system/serial-getty@.service "$sd/getty.target.wants/serial-getty@ttyGS0.service"

# stick-first-boot does these on the stick itself
rm -f "$sd"/*.wants/{rpi-resize,regenerate_ssh_host_keys}.service "$r"/etc/ssh/ssh_host_*
touch "$r/etc/cloud/cloud-init.disabled"
rm -f "$r/etc/ssh/sshd_config.d/rename_user.conf"
echo claudestick > "$r/etc/hostname"
sed -i '/^127\.0\.1\.1/d' "$r/etc/hosts"
printf '127.0.1.1\tclaudestick\n' >> "$r/etc/hosts"

# Nobody can log in until a laptop is paired, and the card is writable for the first start only
sed -i 's|^root:[^:]*:|root:*:|' "$r/etc/shadow"
install -d -m 700 "$r/root/.ssh" "$r/etc/claude-stick"
touch "$r/etc/claude-stick/writable" "$r/etc/claude-stick/first-boot"
: > "$r/etc/machine-id"

# Nothing secret may end up in an image that everyone downloads
if [ -e "$r/root/.ssh/authorized_keys" ] || ls "$r"/etc/ssh/ssh_host_* "$r"/etc/claude-stick/{wifi,view.key} "$r"/etc/wpa_supplicant/wpa_supplicant-*.conf \
   "$r"/etc/NetworkManager/system-connections/* "$r"/var/lib/tailscale/* > /dev/null 2>&1; then
    echo "The image contains keys or networks" >&2; exit 1
fi

df -h "$r" "$fw" | tail -2
sync
fstrim "$r" || true
