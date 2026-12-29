#!/bin/bash
# Start the SD card image twice in an emulated Pi Zero: the first start prepares the card, the second must
# run with the card read-only. The emulator has no USB device port, so that part is not tested.
# Run as root on Linux/WSL, needs qemu-system-arm: test_image.sh IMAGE
set -euo pipefail
work=$(mktemp -d)
loop=
finish() { mountpoint -q "$work/m" && umount "$work/m"; [ -z "$loop" ] || losetup -d "$loop"; rm -rf --one-file-system "$work"; }
trap finish EXIT
cp --sparse=always "$1" "$work/sd.img"
truncate -s 4G "$work/sd.img"   # the emulator wants a power of two, and it leaves room to grow into
part() { loop=$(losetup -fP --show "$work/sd.img"); mkdir -p "$work/m"; mount "$2" "${loop}p$1" "$work/m"; }
part_done() { umount "$work/m"; losetup -d "$loop"; loop=; }

part 1 -oro; cp "$work/m/k612/kernel.img" "$work/m/k612/bcm2708-rpi-zero.dtb" "$work/m/k612/cmdline.txt" "$work/"; part_done
part 2 -orw
cat > "$work/m/etc/systemd/system/report.service" <<'END'
[Unit]
After=stickd.service ssh.service stick-gadget.service
[Service]
Type=oneshot
ExecStart=/bin/bash -c 'sleep 15; { echo "REPORT root=$(findmnt -no FSTYPE /) card=$(findmnt -no OPTIONS /card | cut -c1-2) size=$(( $(lsblk -bno SIZE /dev/mmcblk0p2) >> 20 )) fs=$(df -m --output=size $([ -d /card/etc ] && echo /card || echo /) | tail -1 | tr -d " ") stickd=$(systemctl is-active stickd) ssh=$(systemctl is-active ssh) keys=$(ls /etc/ssh/ssh_host_*_key | wc -l) host=$(hostname) boot=$(findmnt -no OPTIONS /boot/firmware | cut -c1-2)"; stick-card save /etc/hostname && echo "REPORT save=ok card=$(findmnt -no OPTIONS /card | cut -c1-2)"; echo "REPORT failed: $(systemctl --failed --no-legend --plain | cut -d" " -f1 | tr "\\n" " ")"; [ -d /card/etc ] && systemctl poweroff; } > /dev/ttyAMA0 2>&1'
END
ln -s ../report.service "$work/m/etc/systemd/system/multi-user.target.wants/report.service"
# The emulated watchdog restarts at once instead of after a hang
printf '[Manager]\nRuntimeWatchdogSec=0\nRebootWatchdogSec=0\n' > "$work/m/etc/systemd/system.conf.d/stick.conf"
part_done

# The emulator lacks the Pi's power controller
emulator=initcall_blacklist=bcm2835_power_driver_init
start() {
    timeout "${LIMIT:-400}" qemu-system-arm -M raspi0 -kernel "$work/kernel.img" -dtb "$work/bcm2708-rpi-zero.dtb" -display none -monitor none -no-reboot \
        -drive "file=$work/sd.img,if=sd,format=raw" -serial "file:$work/$1.log" \
        -append "$(sed 's/console=serial0,115200/console=ttyAMA0,115200/; s/ quiet//' "$work/cmdline.txt") $emulator" 2> /dev/null || true
    grep -a -E 'REPORT|stick-init|Kernel panic|Internal error' "$work/$1.log" | sed "s/^/$1: /" | cut -c1-260 | tee -a "$work/all" || { echo "$1: nothing useful, the log ends with"; tail -5 "$work/$1.log"; }
}
touch "$work/all"
start first
start second
[ -z "${KEEP:-}" ] || cp "$work"/*.log "$KEEP/"
fails=0
check() { if grep -a -qE "$2" "$work/all"; then echo "PASS  $1"; else echo "FAIL  $1"; fails=1; fi; }
check "the first start asks for a writable card" 'first: .*writable'
check "the second start protects the card" 'second: .*REPORT root=overlay card=ro .*boot=ro'
check "the whole card is used" 'second: .*size=3[0-9]{3} fs=3[0-9]{3}'
check "SSH has its own keys" 'second: .*ssh=active keys=[1-9]'
check "the stick software runs" 'second: .*stickd=active'
check "settings can be saved" 'second: .*REPORT save=ok card=ro'
if grep -a -qE 'Kernel panic|Internal error' "$work/all"; then echo "FAIL  kernel error"; fails=1; fi
exit $fails
