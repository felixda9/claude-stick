#!/bin/bash
# Install or update the stick's software.
#   install.sh [ROOT]   ROOT is a mounted image; without it, this is the running stick
set -euo pipefail
r=${1:-}
here=$(cd "$(dirname "$0")/.." && pwd)
sd=$r/etc/systemd/system

# put SRC DEST MODE: install with Unix line endings, whatever the Windows checkout did
put() { mkdir -p "$(dirname "$r$2")"; tr -d '\r' < "$here/$1" > "$r$2.new"; chmod "$3" "$r$2.new"; chown 0:0 "$r$2.new"; mv "$r$2.new" "$r$2"; }
text() { mkdir -p "$(dirname "$r$1")"; cat > "$r$1"; }
enable() { mkdir -p "$sd/$2.wants"; ln -sf "${3:-/etc/systemd/system/$1}" "$sd/$2.wants/$1"; }
lib=/usr/lib/systemd/system

for f in stick-init stick-gadget stickd; do put pi/$f /usr/local/sbin/$f 755; done
for f in stick-card stick-wifi stick-mcp stick-copy stick-view stick-tailscale; do put pi/$f /usr/local/bin/$f 755; done
put pi/stick-first-boot /usr/local/sbin/stick-first-boot 755
for f in pi/layouts.json pi/view.html target/helper.ps1 target/unix/start.sh; do put $f /usr/local/share/claude-stick/"$(basename $f)" 644; done
for f in "$here"/target/unix/out/helper-*; do
    if [ -f "$f" ]; then install -m644 "$f" "$r/usr/local/share/claude-stick/"; fi
done
for f in stick-gadget stickd; do put pi/$f.service /etc/systemd/system/$f.service 644; done
enable stick-gadget.service sysinit.target
enable stickd.service multi-user.target

text /etc/systemd/system/stick-first-boot.service <<'END'
[Unit]
Description=Claude Stick first start
ConditionPathExists=/etc/claude-stick/writable
ConditionPathExists=/etc/claude-stick/first-boot
After=multi-user.target

[Service]
Type=oneshot
ExecStartPre=/usr/bin/rm /etc/claude-stick/first-boot
ExecStart=/usr/local/sbin/stick-first-boot
END
enable stick-first-boot.service multi-user.target

# USB network: fixed address and DHCP. No router or DNS unless the stick shares its internet, and
# short leases so the computer notices when that changes.
text /etc/systemd/network/10-usb0.network <<'END'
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
DefaultLeaseTimeSec=120
MaxLeaseTimeSec=120
EmitDNS=no
EmitRouter=no
END
enable systemd-networkd.service multi-user.target $lib/systemd-networkd.service

# Wi-Fi without NetworkManager, which needs half a minute to start on this Pi
text /etc/systemd/system/wpa_supplicant@wlan0.service.d/stick.conf <<'END'
[Unit]
ConditionPathExists=/etc/wpa_supplicant/wpa_supplicant-wlan0.conf
[Service]
ExecStartPre=-/usr/sbin/rfkill unblock wifi
ExecStartPost=-/usr/sbin/iw dev wlan0 set power_save off
Restart=always
RestartSec=5
END
text /etc/systemd/system/stick-dhcp.service <<'END'
[Unit]
Description=Wi-Fi address
Requires=sys-subsystem-net-devices-wlan0.device
After=sys-subsystem-net-devices-wlan0.device

[Service]
ExecStart=/usr/sbin/dhcpcd --nobackground --quiet --noipv4ll wlan0
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
END
enable wpa_supplicant@wlan0.service multi-user.target $lib/wpa_supplicant@.service
enable stick-dhcp.service multi-user.target
rm -f "$sd"/*.wants/{NetworkManager,NetworkManager-dispatcher,NetworkManager-wait-online,wpa_supplicant}.service \
      "$sd"/dbus-org.freedesktop.nm-dispatcher.service "$r/etc/NetworkManager/conf.d/10-usb0.conf"

# Nothing here needs these, and they slow down the start or write to the card
for u in cron apparmor bluetooth udisks2 e2scrub_reap keyboard-setup console-setup sshswitch userconfig rpi-eeprom-update \
         cloud-config cloud-final cloud-init-local cloud-init-main cloud-init-network; do rm -f "$sd"/*.wants/$u.service; done
rm -f "$sd"/*.wants/cloud-init-hotplugd.socket \
      "$sd"/timers.target.wants/{e2scrub_all,man-db,apt-daily,apt-daily-upgrade,dpkg-db-backup,fstrim,logrotate}.timer

for u in systemd-binfmt.service proc-sys-fs-binfmt_misc.automount sys-fs-fuse-connections.mount dev-hugepages.mount \
         sys-kernel-debug.mount sys-kernel-tracing.mount systemd-hibernate-clear.service systemd-rfkill.service systemd-rfkill.socket; do
    ln -sf /dev/null "$sd/$u"
done

# Key-only login. PAM would start a whole user session for every connection, which takes seconds here.
printf 'PermitRootLogin prohibit-password\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nUsePAM no\n' | text /etc/ssh/sshd_config.d/00-stick.conf
echo brcmfmac | text /etc/modules-load.d/stick.conf

# The log lives in memory. After a kernel fault the stick restarts instead of staying half alive.
printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=8M\n' | text /etc/systemd/journald.conf.d/stick.conf
echo 'kernel.panic_on_oops = 1' | text /etc/sysctl.d/90-stick.conf
# The Pi's watchdog restarts it when it hangs. Not sooner than a minute: a daemon-reload alone can take 15 seconds
printf '[Manager]\nRuntimeWatchdogSec=60\nRebootWatchdogSec=30\n' | text /etc/systemd/system.conf.d/stick.conf
# Keep the last crash report, which would otherwise only be in memory
printf '[Service]\nExecStartPost=-/usr/local/bin/stick-card save /var/lib/systemd/pstore\n' | text /etc/systemd/system/systemd-pstore.service.d/stick.conf

if [ -z "$r" ]; then
    systemctl daemon-reload
    stick-card save /usr/local /etc/systemd /etc/sysctl.d /etc/modules-load.d /etc/ssh /etc/NetworkManager/conf.d
fi
