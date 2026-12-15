#!/bin/sh
# Guest side: ZFS Test Suite mmap group, as user ztest with passwordless sudo.
sysctl debug.debugger_on_panic=0 kern.panic_reboot_wait_time=0 >/dev/null
ldconfig -m /usr/local/lib
id ztest >/dev/null 2>&1 || pw useradd ztest -m -s /bin/sh
mkdir -p /usr/local/etc/sudoers.d
echo 'ztest ALL=(ALL) NOPASSWD: ALL' > /usr/local/etc/sudoers.d/ztest
mkdir -p /var/tmp/zts && chown ztest /var/tmp/zts
uname -v; /usr/local/sbin/zfs version
su - ztest -c "/usr/local/share/zfs/zfs-tests.sh -v -T mmap -d /var/tmp/zts" 2>&1 | tail -60
echo "zfs-tests exit ${?}"
r=$(ls -d /var/tmp/test_results/*/ 2>/dev/null | tail -1)
[ -n "$r" ] && tar -C "$r" -czf /root/zts-results.tgz . && echo "results in /root/zts-results.tgz from $r"
