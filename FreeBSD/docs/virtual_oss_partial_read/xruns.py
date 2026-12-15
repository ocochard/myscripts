# usage: xruns.py PID -> "play_xruns rec_channels" for that pid on dsp3
# sndctl -v prints a channel's keys, then its values in the same order:
# name parentchan unit caps latency rate format pid proc interrupts xruns
import re, subprocess, sys
out = subprocess.run(['sndctl', '-f', '/dev/dsp3', '-v'], capture_output=True,
                     text=True).stdout.split('\n')
pid = sys.argv[1]
play, rec = 0, 0
for i, l in enumerate(out):
    m = re.match(r'^(dsp3\.virtual_(play|record)\.\d+)$', l.strip())
    if m and i + 10 < len(out) and out[i + 1].strip() in ('dsp3.play.0', 'dsp3.record.0'):
        if out[i + 7].strip() == pid:
            if m.group(2) == 'play':
                play += int(out[i + 10])
            else:
                rec += 1
print(play, rec)
