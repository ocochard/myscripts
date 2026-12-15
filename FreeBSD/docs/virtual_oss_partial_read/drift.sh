#!/bin/sh
# Compare output jitter: timer-paced (-R /dev/null) vs card-paced (-f).
V=/usr/sbin/virtual_oss
COMMON="-S -C 2 -c 2 -r 48000 -b 24 -s 8ms -i 8"
$V $COMMON -R /dev/null -P /dev/dsp3 -d vtimer -t vtimer.ctl & T=$!
$V $COMMON -f /dev/dsp3 -d vcard -t vcard.ctl & C=$!
sleep 3
for i in 1 2 3 4 5 6 7 8 9 10; do
	sleep 30
	t=$(virtual_oss_cmd /dev/vtimer.ctl | grep jitter)
	c=$(virtual_oss_cmd /dev/vcard.ctl | grep jitter)
	echo "$((i*30))s timer[$t] card[$c]"
done
# runtime rx switch on the card-paced instance (existing ctl path)
for i in 1 2 3; do
	virtual_oss_cmd /dev/vcard.ctl -R /dev/null; sleep 5
	virtual_oss_cmd /dev/vcard.ctl -R /dev/dsp3; sleep 5
done
echo "after 3 switches card[$(virtual_oss_cmd /dev/vcard.ctl | grep jitter)]"
kill $T $C; wait
