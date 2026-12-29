#!/bin/bash
# Boot the rescue drive in QEMU as a read-only USB drive and check that the helper connects,
# that Secure Boot accepts it, and that the computer's own disk is not changed by a single byte.
# Run as root on Ubuntu/WSL:  [MEMORY=2048] test_rescue.sh IMG [FOLDER_FOR_SCREENSHOTS]
# It starts one virtual computer after another, each with MEMORY MiB (1024 unless you say otherwise).
# Needs: qemu-system-x86 ovmf socat, and /dev/kvm
set -euo pipefail
img=$(realpath "$1")
shots=${2:-}
[ -z "$shots" ] || { mkdir -p "$shots"; shots=$(realpath "$shots"); }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/test.py" <<'EOF'
import base64, hashlib, json, os, re, shutil, socket, subprocess, sys, threading, time

IMG, WORK, SHOTS = sys.argv[1:4]
MEMORY = os.environ.get("MEMORY", "1024")
OVMF = "/usr/share/OVMF/"
SPEED = 20_000_000  # bytes per second, about what the Pi reads from its card
INNER = 720 << 20
fails = []


def check(boot, name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + boot + ": " + name, "" if ok else "\n" + str(detail)[:3000], flush=True)
    if not ok:
        fails.append(boot + ": " + name)


def sha(path):
    with open(path, "rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
        os.posix_fadvise(f.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)  # don't keep it in memory
        return digest


class Boot:
    """One computer: firmware, the rescue drive on USB, an internal SATA disk, and a fake stick on the network."""

    def __init__(self, name, disk, firmware="secure", vars=None, nic="e1000e", key=None, throttle=True):
        self.name, self.key, self.seconds, self.events = name, key, 0, []
        self.qmp_reply = threading.Condition()
        self.replies = []
        self.srv = socket.create_server(("127.0.0.1", 0))
        self.srv.settimeout(1)
        port = self.srv.getsockname()[1]
        mon = f"{WORK}/{name}.sock"
        cmd = ["qemu-system-x86_64", "-machine", "q35,smm=on,accel=kvm", "-cpu", "host", "-smp", "2", "-m", MEMORY,
               "-display", "none", "-vga", "std", "-no-reboot", "-qmp", f"unix:{mon},server=on,wait=off",
               "-drive", f"if=none,id=stick,format=raw,readonly=on,file={IMG}" + (f",throttling.bps-read={SPEED}" if throttle else ""),
               "-device", "qemu-xhci", "-device", "usb-storage,drive=stick,removable=on,bootindex=1",
               "-drive", f"if=none,id=inner,format=raw,file={disk}", "-device", "ide-hd,drive=inner,bus=ide.0,serial=inner,bootindex=2",
               # Like the stick: DHCP without a router or DNS, and only 10.55.0.1:7000 answers
               "-netdev", f"user,id=n,restrict=on,net=10.55.0.0/24,host=10.55.0.2,dhcpstart=10.55.0.10,"
                          f"guestfwd=tcp:10.55.0.1:7000-cmd:socat STDIO TCP:127.0.0.1:{port}",
               "-device", f"{nic},netdev=n"]
        if firmware != "bios":
            code = "OVMF_CODE_4M.secboot.fd" if firmware == "secure" else "OVMF_CODE_4M.fd"
            # Only for Secure Boot: the other firmware could not save its settings then, and would put them on the disk
            cmd += ["-global", "driver=cfi.pflash01,property=secure,value=on"] if firmware == "secure" else []
            cmd += ["-drive", f"if=pflash,unit=0,format=raw,readonly=on,file={OVMF}{code}",
                    "-drive", f"if=pflash,unit=1,format=raw,file={vars}"]
        self.start = time.time()
        self.p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
        while True:
            try:
                self.mon = socket.socket(socket.AF_UNIX)
                self.mon.connect(mon)
                break
            except OSError:
                if self.p.poll() is not None:
                    sys.exit(f"QEMU did not start ({name})")
                time.sleep(0.05)
        self.monf = self.mon.makefile("r")
        self.monf.readline()
        threading.Thread(target=self._events, daemon=True).start()
        self.qmp("qmp_capabilities")
        if key:
            threading.Thread(target=self._press, daemon=True).start()

    def _events(self):
        try:
            for line in self.monf:
                m = json.loads(line)
                if "event" in m:
                    self.events.append((m["event"], m["timestamp"]["seconds"] + m["timestamp"]["microseconds"] / 1e6))
                else:
                    with self.qmp_reply:
                        self.replies.append(m)
                        self.qmp_reply.notify()
        except OSError:  # QEMU is gone
            pass

    def qmp(self, cmd, **args):
        with self.qmp_reply:
            self.mon.sendall(json.dumps({"execute": cmd, "arguments": args}).encode() + b"\n")
            self.qmp_reply.wait_for(lambda: self.replies, 10)
            return self.replies.pop(0) if self.replies else {}

    def _press(self):  # the menu's shortcut key, until the menu has surely gone by
        while time.time() - self.start < 60 and not self.seconds and self.p.poll() is None:
            try:
                self.qmp("send-key", keys=[{"type": "qcode", "data": self.key}])
            except OSError:
                return
            time.sleep(0.4)

    def wait(self, seconds=180):
        """Wait for the helper. The first connection is cut on purpose: the helper has to come back."""
        first = True
        while time.time() - self.start < seconds:
            try:
                c, _ = self.srv.accept()
            except TimeoutError:
                if self.p.poll() is not None:
                    return False
                continue
            c.settimeout(120)
            self.c, self.f = c, c.makefile("rb")
            try:
                self.hello = self.ask(op="hello")[1]
            except (OSError, ValueError):
                continue
            if first:
                self.seconds = time.time() - self.start
                first = False
                c.shutdown(socket.SHUT_RDWR)
                c.close()
                continue
            return True
        return False

    def ask(self, **q):
        self.c.sendall(json.dumps({"id": "1", **q}).encode() + b"\n")
        out = b""
        while True:
            m = json.loads(self.f.readline())
            out += base64.b64decode(m.get("out", "")) + base64.b64decode(m.get("err", ""))
            if m.get("done"):
                return out.decode(errors="replace"), m

    def run(self, cmd):
        return self.ask(op="run", cmd="d=$(readlink -f /dev/disk/by-id/ata-*_inner); " + cmd)[0].strip()

    def shot(self):
        if SHOTS:
            self.qmp("screendump", filename=f"{SHOTS}/{self.name}.png", format="png")

    def end(self, how="system_powerdown", seconds=40):
        try:
            self.qmp(how)
        except OSError:
            pass
        try:
            self.p.wait(seconds)
            return True
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
            return False


# A disk full of traps, made by the rescue system itself (so its tools are tested too):
# a system partition, NTFS, ext4 that was not shut down cleanly, a hibernated swap partition, LVM, RAID,
# a decoy live system and a decoy persistence partition. Plus two marks of a sleeping system in the firmware.
PREPARE = r"""
set -ex
sgdisk -Z $d >/dev/null
sgdisk -n1:0:+64M -t1:ef00 -n2:0:+64M -t2:0700 -n3:0:+128M -t3:8304 -n4:0:+64M -t4:8200 -n5:0:+128M -t5:8e00 \
       -n6:0:+64M -t6:fd00 -n7:0:+64M -t7:fd00 -n8:0:+64M -t8:8300 -n9:0:+64M -t9:8300 $d >/dev/null
udevadm settle
mkdir -p /m/{1,2,3,8,9,l,r}
mkfs.fat -F32 ${d}1 >/dev/null; mount ${d}1 /m/1; mkdir -p /m/1/EFI/Linux; umount /m/1
mkfs.ntfs -q -f -L Windows ${d}2; ntfs-3g ${d}2 /m/2; echo hello > /m/2/file.txt; umount /m/2
mkswap ${d}4 >/dev/null; printf 'S1SUSPEND\0' | dd of=${d}4 bs=1 seek=4086 conv=notrunc status=none
pvcreate -q ${d}5; vgcreate -q inner ${d}5; lvcreate -q -n data -l 50%FREE inner -y; mkfs.ext4 -q /dev/inner/data
yes | mdadm --create /dev/md/inner --level=1 --raid-devices=2 --metadata=1.2 ${d}6 ${d}7; mkfs.ext4 -q /dev/md/inner
mkfs.ext4 -q ${d}8; mount ${d}8 /m/8; mkdir /m/8/live; head -c 4M /run/live/medium/live/filesystem.squashfs > /m/8/live/filesystem.squashfs
mkfs.ext4 -q -L persistence ${d}9; mount ${d}9 /m/9; echo '/ union' > /m/9/persistence.conf
mkfs.ext4 -q -L system ${d}3; mount ${d}3 /m/3; mount /dev/inner/data /m/l; mount /dev/md/inner /m/r
for i in 3 8 9 l r; do echo hello > /m/$i/file; done
v=/sys/firmware/efi/efivars
printf '\7\0\0\0hibernated' > $v/HibernateLocation-8cf2644b-4b0b-428f-9387-6d876050dc67
printf '\7\0\0\0crash log' > $v/dump-type0-1-1-1700000000-C-cfc8fc79-be2e-4ddc-97f0-9f98bfe298a0
sync; sleep 6; for i in 3 8 9 l r; do echo more > /m/$i/file2; done; sync
echo PREPARED
"""

TOOLS = """ntfs-3g ntfsfix mkfs.fat fsck.fat e2fsck resize2fs btrfs xfs_repair fsck.exfat parted gdisk sgdisk fdisk sfdisk
testdisk photorec ddrescue smartctl nvme efibootmgr cryptsetup lvm mdadm dislocker-fuse dislocker-metadata chntpw grub-install
lspci lsusb lshw dmidecode rsync curl ssh nano less file ip ss mokutil xz""".split()


def inspect(b, secure, trapped):
    """Checks that hold for every way of starting."""
    n = b.name
    out = b.run("id; lsblk; cat /proc/cmdline")
    check(n, "helper answers as root", b.hello.get("os") == "linux" and "uid=0(root)" in out and "boot=live" in out, out)
    if SHOTS:
        print(out, flush=True)
    check(n, "runs from the USB drive", "usb" in b.run("udevadm info -q path $(findmnt -no SOURCE /run/live/medium)")
          or "toram" in out, b.run("findmnt"))
    r = b.run("ip -4 -br addr show scope global; ip route")
    check(n, "address from the stick, without a router", "10.55.0.1" in r and "default" not in r, r)
    r = b.run("ss -Hltn; ss -Hlun | grep -v ':68 '")
    check(n, "nothing listens on the network", not r, r)
    r = b.run("systemctl --failed --plain --no-legend; systemctl is-system-running")
    check(n, "no service failed", r == "running", r)
    alias = "usb:v1D6Bp0104d0100dcEFdsc02dp01ic02isc0Dip00in05"
    r = b.run(f"modprobe -R {alias}; modinfo -F filename cdc_ncm; grep -c 'cdc_ncm$' /lib/modules/$(uname -r)/modules.alias")
    check(n, "the stick's network adapter has a driver", r.startswith("cdc_ncm\n") and "cdc_ncm.ko" in r, r)
    r = b.run("for t in %s; do command -v $t >/dev/null || echo $t; done; "
              "for t in dislocker-fuse xfs_repair testdisk rsync; do ldd $(command -v $t) | grep 'not found'; done" % " ".join(TOOLS))
    check(n, "all repair tools are there", not r, r)
    r = b.run("ps -o user=,comm= -t tty2; cat /etc/hostname; ls /etc/.resolv.conf* 2>/dev/null")
    check(n, "root shell on the second screen, nothing left from the computer that built this", r.split() == ["root", "bash", "rescue"], r)
    r = b.run("free -m | sed -n 2p; du -sm /run/live/overlay 2>/dev/null; systemd-analyze | head -1")
    print(f"      {n}: {b.seconds:.1f} s from power-on to the helper; {r}".replace("\n", "; "), flush=True)
    if not trapped:
        return
    r = b.run("blkid -o export ${d}[2-9]; dumpe2fs -h ${d}3 2>/dev/null | grep features; pvs --noheadings; mdadm --examine --brief ${d}6")
    check(n, "the test disk has all its traps", all(x in r for x in ("TYPE=ntfs", "needs_recovery", "TYPE=swsuspend", "inner", "ARRAY",
          "LABEL=persistence")), r)
    r = b.run("grep $d /proc/mounts; tail -n +2 /proc/swaps; ls /sys/block | grep -E '^(dm|md)'; ls /run/live/persistence 2>/dev/null")
    check(n, "no disk mounted, no swap, LVM, RAID or persistence started", not r, r)
    if secure:
        r = b.run("cd /sys/firmware/efi/efivars; cat HibernateLocation-* | tail -c +5; cat dump-type0-* | tail -c +5")
        check(n, "marks of a sleeping system in the firmware are kept", r == "hibernatedcrash log", r)


def trial(name, disk, before, vars=None, firmware="secure", **kw):
    """Start the rescue system on a copy of the test disk, look around, and compare the disk."""
    inner = f"{WORK}/{name}.img"
    subprocess.run(["cp", "--sparse=always", disk, inner], check=True)
    if vars:
        shutil.copy(vars, f"{WORK}/{name}.vars")
    b = Boot(name, inner, firmware, f"{WORK}/{name}.vars", **kw)
    if not b.wait():
        b.shot()
        b.end("quit")
        return check(name, "helper connects", False, "no connection")
    check(name, "helper connects, and again after the line was cut", True)
    secure = firmware == "secure"
    inspect(b, secure, True)
    if secure:
        r = b.run("mokutil --sb-state; od -An -tu1 -j4 /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c; "
                  "cat /sys/kernel/security/lockdown; dmesg | grep -i 'secure boot'")
        check(name, "Secure Boot is on", re.search(r"SecureBoot enabled\s+1\s", r) and "none [integrity]" in r, r)
        print("      " + r.replace("\n", "\n      "), flush=True)
    if firmware == "bios":
        r = b.run("ls /sys/firmware/efi 2>&1")
        check(name, "started without UEFI", "No such file" in r, r)
    if kw.get("key") == "m":
        r = b.run("findmnt -no FSTYPE /run/live/medium; grep -c ^/dev/sd /proc/mounts")
        check(name, "runs from memory, the USB drive is free", r == "tmpfs\n0", r)
    # Everything a curious helper would do first: list, identify, read. None of it may write.
    b.run("lsblk -f; blkid; fdisk -l; pvs; lvs; vgs; mdadm --examine --scan; smartctl -a $d; testdisk /list; lshw -short; dmidecode")
    kernel = time.time() - float(b.run("cut -d' ' -f1 /proc/uptime"))
    b.shot()
    check(name, "power button turns it off", b.end())
    r = [t - kernel for e, t in b.events if e == "RTC_CHANGE" and t > kernel]
    check(name, "hardware clock not set", not r, r)
    after = sha(inner)
    os.remove(inner)
    check(name, "internal disk unchanged", after == before, f"{before}\n{after}")
    if after == before:
        print(f"      SHA-256 before and after: {after}", flush=True)


def leave(disk, vars):
    """The last menu entry restarts the computer, which ends QEMU because of -no-reboot."""
    shutil.copy(vars, f"{WORK}/leave.vars")
    b = Boot("leave", disk, "secure", f"{WORK}/leave.vars", key="r")
    try:
        b.p.wait(70)
    except subprocess.TimeoutExpired:
        b.shot()
    check("leave", "the menu can restart the computer", b.p.poll() == 0)
    b.end("quit")


disk, vars = f"{WORK}/inner.img", f"{WORK}/inner.vars"
with open(disk, "wb") as f:
    f.truncate(INNER)
shutil.copy(OVMF + "OVMF_VARS_4M.ms.fd", vars)
b = Boot("prepare", disk, "secure", vars, throttle=False)
if not b.wait():
    b.shot()
    b.end("quit")
    sys.exit("FAIL  the rescue system did not start")
r = b.run(PREPARE)
check("prepare", "test disk made with the rescue system's tools", re.search("^PREPARED$", r, re.M), r)
b.end("quit")  # like pulling the plug: the file systems stay unclean
if fails:
    sys.exit(1)
before = sha(disk)

trial("secure-boot", disk, before, vars)
trial("uefi-memory", disk, before, OVMF + "OVMF_VARS_4M.fd", firmware="uefi", key="m", nic="usb-net")
trial("old-bios", disk, before, firmware="bios")
leave(disk, vars)
print("ALL PASS" if not fails else f"{len(fails)} FAILED: {fails}")
sys.exit(bool(fails))
EOF
# A private network, so that the test can neither reach nor disturb anything else
unshare --net sh -c 'ip link set lo up && exec "$@"' - python3 -I "$work/test.py" "$img" "$work" "$shots"
