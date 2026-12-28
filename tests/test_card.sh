#!/bin/bash
# Test stick-card on a throwaway disk image with the stick's read-only layout. Run as root on Linux/WSL.
# Everything happens in a private mount namespace, so nothing on this machine changes.
set -euo pipefail
[ "${1:-}" = inside ] || exec unshare -m --propagation private bash "$0" inside
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -f "$work/card.img"' EXIT
truncate -s 64M "$work/card.img"
mkfs.ext4 -q "$work/card.img"
mkdir "$work/m"
mount -o loop "$work/card.img" "$work/m"
mkdir -p "$work"/m/{etc/claude-stick,usr/local/bin,var/lib,card}
echo old > "$work/m/etc/claude-stick/a"
echo gone > "$work/m/etc/claude-stick/b"
printf '#!/bin/bash\nsleep 4\n' > "$work/m/usr/local/bin/busy"
mount -o remount,ro "$work/m"
mkdir "$work/o"; mount -t tmpfs none "$work/o"
mkdir "$work"/o/{up,work,root}
mount -t overlay -o lowerdir="$work/m",upperdir="$work/o/up",workdir="$work/o/work" overlay "$work/o/root"
r=$work/o/root
mount --move "$work/m" $r/card
# Enough of a system around it to run the script
for d in usr/bin usr/lib usr/lib64 usr/sbin proc dev run sys; do [ -d /$d ] && { mkdir -p $r/$d; mount --rbind /$d $r/$d; }; done
for l in bin lib lib64 sbin; do ln -s usr/$l $r/$l; done
mkdir -p $r/tmp
tr -d '\r' < "$here/pi/stick-card" > $r/usr/local/bin/stick-card
chmod +x $r/usr/local/bin/*
fails=0
onstick() { chroot $r /usr/bin/env PATH=/usr/local/bin:/usr/bin:/usr/sbin "$@"; }
state() { findmnt -no OPTIONS $r/card | cut -c1-2; }
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1: got '$2', wanted '$3'"; fails=1; fi; }

check "starts read-only" "$(state)" ro
cat $r/etc/claude-stick/* > /dev/null
echo new > $r/etc/claude-stick/a; rm $r/etc/claude-stick/b
check "changes stay in memory" "$(cat $r/card/etc/claude-stick/a)" old
onstick stick-card save /etc/claude-stick
check "save writes, removes and locks again" "$(cat $r/card/etc/claude-stick/*) $(state)" "new ro"
onstick stick-card save /usr/local
check "it can replace itself" "$(state)" ro
for i in 1 2 3 4 5; do echo $i > $r/etc/claude-stick/a; onstick stick-card save /etc/claude-stick; done
check "repeated saves" "$(cat $r/card/etc/claude-stick/a) $(state)" "5 ro"
check "store" "$(echo hi | onstick stick-card store t.img) $(cat $r/card/var/lib/claude-stick/t.img) $(state)" "$(echo hi | sha256sum | cut -c1-64) hi ro"
code=0; onstick stick-card run false || code=$?
check "run keeps the exit code" "$code $(state)" "1 ro"
code=0; onstick stick-card save "" 2> /dev/null || code=$?
check "an empty path is refused" "$code $([ -d $r/card/etc ] && echo there) $(state)" "2 there ro"
exit $fails
