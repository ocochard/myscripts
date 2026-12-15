#!/bin/sh
# 1 h, -A 2000 with no recorder: the null clock paces against the card.
${1:?usage: drift1h.sh VIRTUAL_OSS_BINARY} -S -C 2 -c 2 -r 48000 -b 24 -s 8ms -i 8 -A 2000 -f /dev/dsp3 -d vdrift -t vdrift.ctl & P=$!
sleep 3
for i in $(jot 12); do
	sleep 300
	echo "$((i*5)) min: $(virtual_oss_cmd /dev/vdrift.ctl | sed -n 's/Output jitter: //p')  xruns/rec $(python3 $(dirname $0)/xruns.py $P)"
done
kill $P; wait
