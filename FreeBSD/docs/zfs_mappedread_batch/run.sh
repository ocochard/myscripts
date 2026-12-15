#!/bin/sh
# Guest side of the mappedread() A/B (kern-test-vm): a ZFS pool on an md
# file, then mappedread_test perf and verify.
sysctl debug.debugger_on_panic=0 kern.panic_reboot_wait_time=0 >/dev/null
truncate -s 3g /root/pool.img
md=$(mdconfig -a -t vnode -f /root/pool.img)
zpool create -f -O compression=off -O atime=off tp "$md" || exit 1
sysctl vfs.zfs.arc.max vfs.zfs.dio_enabled
T=/root/test/mappedread_test
for bs in 1024 32768; do
	$T perf /tp/perf 1024 "$bs" 5
done
$T verify /tp/verify 64
echo "verify exit $?"
sysctl kstat.zfs.misc.arcstats.size
zpool destroy tp
mdconfig -d -u "$md"
