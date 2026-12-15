#!/bin/sh
# Prototype check: recording device opened only while a client records.
V=$1
$V -S -C 2 -c 2 -r 48000 -b 24 -s 8ms -i 8 -A 2000 -f /dev/dsp3 -d vod -t vod.ctl & P=$!
sleep 2
fds() { procstat -f $P | awk '$NF ~ /dsp3/ {print $5}' | sort | tr '\n' ' '; }
jit() { virtual_oss_cmd /dev/vod.ctl | sed -n 's/Output jitter: //p'; }
echo "idle: dsp3 fds [$(fds)] jitter $(jit)"
for i in 1 2 3; do
	dd if=/dev/vod of=/dev/null bs=4800 count=200 2>/dev/null & D=$!
	sleep 1; echo "cycle $i reading: [$(fds)]"
	wait $D
	sleep 1; echo "cycle $i +1s after close: [$(fds)]"
	sleep 2; echo "cycle $i +3s after close: [$(fds)] jitter $(jit)"
done
kill $P; wait
