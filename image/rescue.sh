#!/bin/bash
# Build the rescue drive: a small Debian that boots from USB on a PC that no longer starts,
# and runs the Claude Stick helper there. Run as root on Ubuntu/WSL:
#   [SNAPSHOT=20261228T000000Z] [COMP=zstd|xz] rescue.sh OUT_IMG HELPER_BINARY
# SNAPSHOT takes the packages of that day from snapshot.debian.org, to repeat an earlier build.
# Needs: mmdebstrap debian-archive-keyring squashfs-tools dosfstools mtools fdisk
set -euo pipefail
out=$1 helper=$2
suite=trixie
comp=${COMP:-zstd}
[ "$(id -u)" = 0 ] || { echo "Run this as root." >&2; exit 1; }
[ -s "$helper" ] || { echo "No helper program at $helper" >&2; exit 1; }
for t in mmdebstrap mksquashfs mkfs.fat mcopy sfdisk; do
    command -v $t > /dev/null || { echo "Missing program: $t (see the top of this file)" >&2; exit 1; }
done

# Everything happens in one folder. Mounts are made in private namespaces, so they vanish by themselves.
work=$(mktemp -d)
cleanup() {
    status=$?
    rm -rf --one-file-system "$work"
    rm -f "$out.part"
    [ $status = 0 ] || echo "Failed, no new image was made." >&2
}
trap cleanup EXIT
trap 'exit 1' INT TERM
r=$work/r
inside() { unshare --mount sh -c 'mount -t proc proc "$0/proc" && mount --rbind /dev "$0/dev" && exec chroot "$0" "$@"' "$r" "$@"; }

mirror=http://deb.debian.org/debian security=http://deb.debian.org/debian-security valid=true
if [ -n "${SNAPSHOT:-}" ]; then
    mirror=http://snapshot.debian.org/archive/debian/$SNAPSHOT
    security=http://snapshot.debian.org/archive/debian-security/$SNAPSHOT
    valid=false
fi
signed="[signed-by=/usr/share/keyrings/debian-archive-keyring.gpg]"

packages=(
    # the system itself
    linux-image-amd64 live-boot live-boot-initramfs-tools busybox zstd
    systemd-sysv systemd-resolved udev dbus login kmod iproute2 iputils-ping procps
    # signed boot files, and GRUB to repair other systems with
    shim-signed grub-efi-amd64-signed grub-efi-amd64-bin grub-pc-bin grub2-common efibootmgr
    # disks and file systems
    fdisk gdisk parted ntfs-3g dosfstools e2fsprogs btrfs-progs xfsprogs exfatprogs
    cryptsetup-bin dislocker lvm2 mdadm
    # rescue and health
    testdisk gddrescue smartmontools nvme-cli chntpw
    # hardware, network and files
    pciutils usbutils lshw dmidecode curl ca-certificates openssh-client rsync nano less file xz-utils
)

# Not unpacked at all: documentation, translations, and drivers a rescue system has no use for.
# Screens work through the firmware (nomodeset), so graphics drivers can go too. Licences stay.
cat > "$work/dpkg.cfg" <<'EOF'
force-confold
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/locale/*
path-exclude=/usr/share/lintian/*
path-exclude=/usr/share/bug/*
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/lib/grub/x86_64-efi/monolithic/*
path-exclude=/usr/lib/grub/x86_64-efi-signed/gcd*
path-exclude=/usr/lib/grub/x86_64-efi-signed/grubnet*
path-exclude=/usr/lib/modules/*/kernel/sound/*
path-exclude=/usr/lib/modules/*/kernel/drivers/gpu/drm/*
path-exclude=/usr/lib/modules/*/kernel/drivers/media/*
path-exclude=/usr/lib/modules/*/kernel/drivers/net/wireless/*
path-exclude=/usr/lib/modules/*/kernel/drivers/bluetooth/*
path-exclude=/usr/lib/modules/*/kernel/drivers/infiniband/*
path-exclude=/usr/lib/modules/*/kernel/drivers/isdn/*
path-exclude=/usr/lib/modules/*/kernel/drivers/comedi/*
path-exclude=/usr/lib/modules/*/kernel/drivers/iio/*
path-exclude=/usr/lib/modules/*/kernel/drivers/staging/*
path-exclude=/usr/lib/modules/*/kernel/net/bluetooth/*
path-exclude=/usr/lib/modules/*/kernel/net/mac80211/*
path-exclude=/usr/lib/modules/*/kernel/net/wireless/*
EOF

# INITRD=No: the start-up files are made below, once everything is configured
INITRD=No unshare --mount mmdebstrap --mode=root --variant=minbase --architectures=amd64 --format=directory \
    --keyring=/usr/share/keyrings/debian-archive-keyring.gpg \
    --aptopt='APT::Install-Recommends "false"' --aptopt="Acquire::Check-Valid-Until \"$valid\"" \
    --dpkgopt="$work/dpkg.cfg" --include="$(IFS=,; echo "${packages[*]}")" \
    "$suite" "$r" \
    "deb $signed $mirror $suite main" \
    "deb $signed $mirror $suite-updates main" \
    "deb $signed $security $suite-security main"
kver=$(basename "$r"/usr/lib/modules/*)

etc() { mkdir -p "$(dirname "$r/etc/$1")"; cat > "$r/etc/$1"; }  # etc FILE < contents

# --- Leave the computer's own disks alone ---

# live-boot looks through (and mounts) every disk when its own is slow to appear. Even a read-only
# mount can write to a file system that was not shut down cleanly, so it may only use our drive.
cat > "$r/usr/lib/live/boot/9999-only-our-drive" <<'EOF'
find_livefs() { [ -b "$LIVE_MEDIA" ] && check_dev null "$LIVE_MEDIA" skip_uuid_check; }
EOF

# No RAID or LVM volume starts by itself. "mdadm --assemble --scan" and "vgchange -ay" still work by hand.
mkdir -p "$r/etc/udev/rules.d"
ln -s /dev/null "$r/etc/udev/rules.d/64-md-raid-assembly.rules"
ln -s /dev/null "$r/etc/udev/rules.d/69-lvm.rules"
: | etc mdadm/mdadm.conf
printf 'activation {\n    auto_activation_volume_list = []\n}\n' | etc lvm/lvmlocal.conf

# Only the services named here start. That leaves out disk checks, trimming, scrubbing and monitoring.
echo 'disable *' | etc systemd/system-preset/00-rescue.preset
systemctl --quiet --root="$r" preset-all

# Never: sleep or hibernate (writes to swap), erase another system's hibernation mark or
# saved crash logs in the firmware, mount disks by partition type, or set the hardware clock.
for u in sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target \
         systemd-hibernate-clear.service systemd-pstore.service systemd-timedated.service; do
    ln -sf /dev/null "$r/etc/systemd/system/$u"
done
mkdir -p "$r/etc/systemd/system-generators"
ln -s /dev/null "$r/etc/systemd/system-generators/systemd-gpt-auto-generator"
etc systemd/logind.conf.d/rescue.conf <<'EOF'
[Login]
NAutoVTs=0
ReserveVT=0
HandleLidSwitch=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
EOF

# --- Network: every wired adapter asks for an address, the stick's among them ---

etc systemd/network/wired.network <<'EOF'
[Match]
Type=ether
Kind=!*

[Network]
DHCP=ipv4
LLMNR=no
MulticastDNS=no

[DHCPv4]
ClientIdentifier=mac
SendHostname=no
UseHostname=no
EOF
printf '[Resolve]\nDNSStubListener=no\nLLMNR=no\nMulticastDNS=no\n' | etc systemd/resolved.conf.d/rescue.conf
ln -sf /run/systemd/resolve/resolv.conf "$r/etc/resolv.conf"
echo rescue | etc hostname
printf '127.0.0.1\tlocalhost rescue\n::1\tlocalhost\n' | etc hosts
printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=32M\n' | etc systemd/journald.conf.d/rescue.conf
: | etc machine-id
: | etc fstab

# --- First screen: the helper. Second screen: a shell. ---

install -m 755 "$helper" "$r/usr/local/bin/claude-stick-helper"
cat > "$r/usr/local/sbin/claude-stick-screen" <<'EOF'
#!/bin/bash
# Shows the message, keeps it at the top, and runs the helper below it for as long as the computer is on
printf '\033[r\033[H\033[2J'
cat <<'END'

  Claude Stick rescue system

  Claude can now work on this computer through the stick.
  Starting it has not changed anything on your disks.
  To stop, turn the computer off. Alt+F2 opens a shell, Alt+F1 comes back here.

END
printf '\033[9r\033[9H'
while :; do
    claude-stick-helper
    echo "Waiting for the stick..."
    sleep 3
done
EOF
chmod 755 "$r/usr/local/sbin/claude-stick-screen"
etc systemd/system/claude-stick-helper.service <<'EOF'
[Unit]
Description=Claude Stick helper on the first screen
After=systemd-networkd.service

[Service]
ExecStart=/usr/local/sbin/claude-stick-screen
Environment=HOME=/root USER=root LOGNAME=root SHELL=/bin/bash TERM=linux LANG=C.UTF-8
WorkingDirectory=/root
StandardInput=tty
TTYPath=/dev/tty1
TTYReset=yes
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
etc systemd/system/getty@tty2.service.d/rescue.conf <<'EOF'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin root --noclear %I linux
EOF
etc motd <<'EOF'

Claude Stick rescue system. "lsblk -f" lists the computer's disks. None is used until you mount it.
Changes to the rescue system itself are gone after a restart.

EOF
systemctl --quiet --root="$r" enable claude-stick-helper.service getty@tty2.service systemd-networkd.service \
    systemd-resolved.service
systemctl --quiet --root="$r" set-default multi-user.target

# --- Start-up files: only what is needed to read a USB drive ---

rm -f "$r"/usr/share/initramfs-tools/hooks/{lvm2,mdadm,dmsetup,ntfs_3g,fuse,btrfs,thermal}
sed -i -E 's/^(\s*)(auto|manual)_add_modules .*/\1:/' "$r/usr/share/initramfs-tools/hooks/live"
printf 'MINIMAL=true\nDISABLE_CDROM=true\nDISABLE_DM_VERITY=true\nDISABLE_FUSE=true\n' | etc live/boot.conf
printf 'MODULES=list\nBUSYBOX=y\nCOMPRESS=zstd\nCOMPRESSLEVEL=19\nRESUME=none\n' | etc initramfs-tools/conf.d/rescue
printf '%s\n' xhci_pci ehci_pci ohci_pci uhci_hcd usb_storage uas sd_mod usbhid hid_generic \
    loop squashfs overlay vfat nls_cp437 nls_iso8859-1 nls_ascii nls_utf8 | etc initramfs-tools/modules
inside mkinitramfs -o /boot/initrd.img "$kver"

# --- Put the drive together ---

m=$work/m
mkdir -p "$m/live" "$m/EFI/BOOT" "$m/EFI/debian"
mv "$r/boot/initrd.img" "$m/live/initrd.img"
mv "$r/boot/vmlinuz-$kver" "$m/live/vmlinuz"

# Debian's signed files. The signed GRUB reads /EFI/debian/grub.cfg on the drive it came from.
cp "$r/usr/lib/shim/shimx64.efi.signed" "$m/EFI/BOOT/BOOTX64.EFI"
cp "$r/usr/lib/shim/mmx64.efi.signed" "$m/EFI/BOOT/mmx64.efi"
cp "$r/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed" "$m/EFI/BOOT/grubx64.efi"

# dislocker-find and xfs_scrub are the only programs that need all of Ruby and a 30 MB language table.
# "lsblk -f" finds BitLocker disks too, and xfs_repair does the repairs.
rm -rf "$r"/usr/bin/{dislocker-find,ruby*,erb*,irb*,gem*,rake*,racc*,rdoc*,ri3*,bundle*} "$r"/usr/lib/ruby \
    "$r"/usr/share/{ruby-rubygems,rubygems-integration} "$r"/usr/sbin/xfs_scrub* "$r"/usr/lib/x86_64-linux-gnu/libicu*
rm -rf "${r:?}"/boot/* "$r"/var/log/* "$r"/var/cache/{apt,debconf,ldconfig}/* "$r"/var/lib/apt/lists/* "$r"/tmp/*

# The packages keep a copy of the DNS settings of the computer that builds this. It must not go along.
rm -f "$r"/etc/.resolv.conf* "$r"/etc/nvme/host{id,nqn}

case $comp in
    zstd) level="-Xcompression-level 22";;
    xz) level="-Xbcj x86";;
    *) echo "COMP must be zstd or xz" >&2; exit 1;;
esac
# shellcheck disable=SC2086
mksquashfs "$r" "$m/live/filesystem.squashfs" -comp "$comp" $level -b 256K -mem 1G -noappend -no-progress -quiet

# The system finds its own drive by this number, so no other disk can be taken for it
id=$(sha256sum "$m/live/filesystem.squashfs" | cut -c1-8 | tr a-f A-F)
# Leaving is a restart: going on from here to Windows can make BitLocker ask for its recovery key.
cat > "$m/EFI/debian/grub.cfg" <<EOF
set timeout=3
set options="boot=live live-media=/dev/disk/by-uuid/${id:0:4}-${id:4:4} nopersistence nonetworking noresume nohibernate systemd.gpt_auto=0 nomodeset quiet loglevel=3"

menuentry "Claude Stick rescue system" {
    echo "Starting the rescue system. This can take a minute."
    linux /live/vmlinuz \$options
    initrd /live/initrd.img
}
menuentry "Claude Stick rescue system, copied to memory first (M)" --hotkey=m {
    echo "Copying the rescue system to memory. This can take a minute or two."
    linux /live/vmlinuz \$options toram=filesystem.squashfs
    initrd /live/initrd.img
}
menuentry "Restart, without the rescue system (R)" --hotkey=r {
    echo "If this menu comes back, unplug the stick."
    sleep 2
    reboot
}
EOF
cat > "$m/README.txt" <<'EOF'
This drive is the Claude Stick rescue system.

It is only for a computer that no longer starts: turn it on, open its boot menu
(often F12, F11, F9 or Esc) and choose this USB drive.
You don't need anything here while the computer works.
EOF
sed -i 's/$/\r/' "$m/README.txt"

# One FAT32 partition at 1 MiB. FAT32 needs at least 65525 clusters, here of 2 KiB.
size=$(( $(du -sm --apparent-size "$m" | cut -f1) + 6 ))
[ $size -ge 136 ] || size=136
img=$out.part
rm -f "$img"
truncate -s $((size + 1))M "$img"
printf 'label: dos\nlabel-id: 0x%s\n2048,,c,*\n' "$id" | sfdisk --quiet "$img"
mkfs.fat -F 32 -s 4 -h 2048 -i "$id" -n CLAUDESTICK --offset 2048 "$img" $((size * 1024)) > /dev/null
MTOOLS_SKIP_CHECK=1 mcopy -s -m -i "$img@@1M" "$m"/* ::

# Old computers without UEFI: GRUB in the first sector and the unused space after it
grub=/usr/lib/grub/i386-pc
inside grub-mkimage -O i386-pc -p '(,msdos1)/EFI/debian' -o /tmp/core.img \
    biosdisk part_msdos fat normal linux echo test sleep reboot
[ "$(stat -c %s "$r/tmp/core.img")" -lt $((2047 * 512)) ]
dd if="$r$grub/boot.img" of="$img" bs=440 count=1 conv=notrunc status=none
dd if="$r/tmp/core.img" of="$img" bs=512 seek=1 conv=notrunc status=none
sync "$img"
mv "$img" "$out"

echo "--- result"
echo "Debian $(cat "$r/etc/debian_version"), kernel $kver, $(chroot "$r" dpkg-query -f '.\n' -W | wc -l) packages"
(cd "$m" && du -h --apparent-size live/* EFI/BOOT/*)
sfdisk -l "$out" | tail -2
ls -l "$out"
