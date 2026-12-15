#!/bin/sh
# -O (playback device as master) with -A: playback underruns and recording.
V=${1:?usage: sync.sh VIRTUAL_OSS_BINARY}
COMMON="-S -C 2 -c 2 -r 48000 -b 24 -s 8ms -i 8"
run() {
	name=$1; shift
	$V $COMMON "$@" -d $name -t $name.ctl & P=$!
	sleep 3
	x0=$(python3 $(dirname $0)/xruns.py $P)
	sleep 10
	x1=$(python3 $(dirname $0)/xruns.py $P)
	echo "[$*] idle 10 s: xruns/rec-channels before [$x0] after [$x1]"
	for i in 1 2 3; do
		r=$(python3 $(dirname $0)/rec1s.py /dev/$name)
		x=$(python3 $(dirname $0)/xruns.py $P)
		echo "  cycle $i: $r; during: xruns/rec-channels [$x]"
		sleep 3
	done
	echo "  after cycles: [$(python3 $(dirname $0)/xruns.py $P)]"
	kill $P; wait $P
}
run vo1 -O /dev/dsp3 -R /dev/null
run vo2 -A 2000 -O /dev/dsp3 -R /dev/null
run vo3 -O /dev/dsp3 -R /dev/dsp3
run vo4 -A 2000 -O /dev/dsp3 -R /dev/dsp3
run vo5 -A 2000 -f /dev/dsp3
