#!/bin/sh
# hdac1 interrupts/s and RAPL package power, stock -f vs prototype -A 2000.
# usage: power.sh <prototype virtual_oss binary>
PROTO=$1
T=60
ARGS="-S -C 2 -c 2 -r 48000 -b 24 -s 8ms -i 8 -f /dev/dsp3 -d dsp -l dsp.loop -t vdsp.ctl"
irq() { vmstat -i | awk '/hdac1/ {print $(NF-1)}'; }
nrj() { cpucontrol -m 0xc001029b /dev/cpuctl0 | awk '{print $NF}'; }
# energy unit: 1/2^ESU J, ESU = bits 12:8 of RAPL_PWR_UNIT
ESU=$(( ($(cpucontrol -m 0xc0010299 /dev/cpuctl0 | awk '{print $NF}') >> 8) & 0x1f ))
measure() {
	i0=$(irq); e0=$(nrj); sleep $T; i1=$(irq); e1=$(nrj)
	d=$(( e1 - e0 )); [ $d -lt 0 ] && d=$(( d + 4294967296 ))
	printf "%-34s irq/s %4d  RAPL %s W\n" "$1" $(( (i1 - i0) / T )) \
	    $(echo "scale=2; $d / 2^$ESU / $T" | bc)
}
measure "stock -f (service)"
service virtual_oss onestop >/dev/null
sleep 2
$PROTO -B -D /var/run/virtual_oss/dsp.pid -A 2000 $ARGS
sleep 3
measure "prototype -A 2000, idle"
dd if=/dev/dsp of=/dev/null bs=4800 2>/dev/null & D=$!
sleep 2
measure "prototype -A 2000, recording"
kill $D; wait $D 2>/dev/null
sleep 3
measure "prototype -A 2000, idle again"
echo "jitter: $(virtual_oss_cmd /dev/vdsp.ctl | sed -n 's/Output jitter: //p')"
kill $(cat /var/run/virtual_oss/dsp.pid); sleep 2
service virtual_oss onestart >/dev/null
sleep 3
measure "stock -f (service again)"
service virtual_oss onestatus
