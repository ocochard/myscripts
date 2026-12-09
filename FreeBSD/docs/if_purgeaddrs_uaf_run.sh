#!/bin/sh
# 1. If the kernel has the test-only fault injection, force the race:
#    SIOCAIFADDR links the ifa, sleeps holding in_control_sx, then rolls
#    back (fail1) while "ifconfig lagg0 destroy" is in if_purgeaddrs().
# 2. Replicate tests/sys/net/if_lagg_test.sh:up_destroy_stress.
if [ -f /root/ran ]; then
	echo "RESULT: previous boot did not finish (panic)"
	rm -f /root/ran
	exit 1
fi
touch /root/ran; sync
sysctl debug.debugger_on_panic=0 kern.panic_reboot_wait_time=0 >/dev/null
cd /tmp
ifaddr_inuse() { vmstat -m | awk '$1 == "ifaddr" { print $2 }'; }
if sysctl -n net.inet.ip.test_aifaddr_fail_ms >/dev/null 2>&1; then
	echo "inject: ifaddr InUse before: $(ifaddr_inuse)"
	ifconfig lagg0 create >/dev/null
	ifconfig lagg0 destroy
	sysctl net.inet.ip.test_aifaddr_fail_ms=300 >/dev/null
	i=0
	while [ $i -lt 20 ]; do
		ifconfig lagg0 create >/dev/null
		ifconfig lagg0 inet 192.0.2.2/24 2>/dev/null &
		sleep 0.1
		ifconfig lagg0 destroy
		wait
		i=$((i + 1))
	done
	sysctl net.inet.ip.test_aifaddr_fail_ms=0 >/dev/null
	sleep 2
	echo "inject: ifaddr InUse after: $(ifaddr_inuse)"
	echo "RESULT: inject survived $i rounds"
fi
DURATION=${DURATION:-180}
ADDR=192.0.2.2; MASK=24
TAP0=$(ifconfig tap create); TAP1=$(ifconfig tap create)
TAP2=$(ifconfig tap create); TAP3=$(ifconfig tap create)
LAGG=$(ifconfig lagg create)
for t in $TAP0 $TAP1 $TAP2 $TAP3; do ifconfig $t inet6 ifdisabled up; done
: > up_count.txt; : > destroy_count.txt
(
end=$(( $(date +%s) + DURATION ))
while [ $(date +%s) -lt $end ]; do
	ifconfig $LAGG inet6 ifdisabled
	{ sleep 0.005 && ifconfig $LAGG up laggport $TAP0 laggport $TAP1 \
	    laggport $TAP2 laggport $TAP3 ${ADDR}/${MASK} 2>/dev/null &&
	    echo -n . >> up_count.txt ; } &
	{ sleep 0.00$(jot -r 1 0 9999 | xargs printf %04d) &&
	    ifconfig $LAGG destroy && echo -n . >> destroy_count.txt ; } &
	wait
	ifconfig $LAGG create >/dev/null
done
)
echo "RESULT: stress survived ${DURATION}s up=$(stat -f %z up_count.txt) destroy=$(stat -f %z destroy_count.txt)"
rm -f /root/ran
