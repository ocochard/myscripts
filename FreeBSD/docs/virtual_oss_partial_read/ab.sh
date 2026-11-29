#!/bin/sh
# A/B: run a private virtual_oss instance (null backend, devices vt/vt.loop)
# with each binary and block size, drive it with wine_model.py.
# usage: ab.sh SECONDS BIN... (run as root)
S=$(dirname "$0")
# BIN: virtual_oss binaries to compare, e.g. /usr/sbin/virtual_oss ./virtual_oss
secs=$1; shift
for bin in "$@"; do
	for s in 20ms 25ms 40ms; do
		$bin -S -C 2 -c 2 -r 48000 -b 24 -s $s -i 8 -f /dev/null \
		    -d vt -l vt.loop -t vt.ctl &
		pid=$!
		sleep 1
		printf '%-20s -s %-5s ' "$bin" "$s"
		python3 -I $S/wine_model.py /dev/vt /dev/vt.loop "$secs"
		kill $pid; wait $pid 2>/dev/null
		sleep 0.5
	done
done
