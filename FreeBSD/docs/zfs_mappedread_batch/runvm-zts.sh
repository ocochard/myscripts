#!/bin/sh
# Boot the ZTS image once with the named kernel (stdio console, 1800 s
# limit), then copy out /root/results and /root/zts-results.tgz.
#   sudo sh runvm-zts.sh kernel-name
set -u
IMG=/zroot/vm/zts-test.img; VM=ztstest; K=$1
FIRMWARE=/usr/local/share/uefi-firmware/BHYVE_UEFI.fd
MD=$(mdconfig -a -t vnode -f "$IMG"); fsck_ufs -y "/dev/${MD}p2" >/dev/null 2>&1
MNT=$(mktemp -d /tmp/zvm.XXXX); mount "/dev/${MD}p2" "$MNT"
sed -i '' "s/^kernel=.*/kernel=\"$K\"/" "$MNT/boot/loader.conf"
rm -f "$MNT/root/results" "$MNT/root/zts-results.tgz"
umount "$MNT"; mdconfig -du "$MD"
kldload -n vmm
bhyvectl --destroy --vm="$VM" 2>/dev/null
timeout -s KILL 1800 bhyve -c 4 -m 8G -A -H -P -u -l bootrom,"$FIRMWARE" \
    -s 0:0,hostbridge -s 1:0,lpc -s 4:0,virtio-blk,"$IMG" \
    -l com1,stdio "$VM" < /dev/null > "/tmp/zts-console.$K" 2>&1
echo "==> bhyve exit $?"
bhyvectl --destroy --vm="$VM" 2>/dev/null
MD=$(mdconfig -a -t vnode -f "$IMG"); fsck_ufs -y "/dev/${MD}p2" >/dev/null 2>&1
mount -o ro "/dev/${MD}p2" "$MNT"
cp "$MNT/root/results" "/tmp/zts-results.$K.txt" 2>/dev/null || echo "==> no results"
cp "$MNT/root/zts-results.tgz" "/tmp/zts-results.$K.tgz" 2>/dev/null
umount "$MNT"; mdconfig -du "$MD"; rmdir "$MNT"
chmod a+r /tmp/zts-results.$K.* /tmp/zts-console.$K 2>/dev/null
cat "/tmp/zts-results.$K.txt" 2>/dev/null
