# Stream start race: write 5 ms, pause, write 100 ms; report gaps between
# first and last sound.  usage: startrace.py DSP LOOP PAUSE_MS
import array, fcntl, math, os, struct, sys, threading, time
DSP, LOOP, PAUSE = sys.argv[1], sys.argv[2], float(sys.argv[3]) / 1000
def setup(fd):
    for req, v in ((0xc0045005, 0x10), (0xc0045006, 2), (0xc0045002, 48000)):
        fcntl.ioctl(fd, req, struct.pack('i', v))
def tone(n):
    return array.array('h', [4096] * (2 * n)).tobytes()
rec = bytearray(); stop = False
def recorder():
    fd = os.open(LOOP, os.O_RDONLY); setup(fd)
    while not stop:
        rec.extend(os.read(fd, 1920))
t = threading.Thread(target=recorder); t.start(); time.sleep(0.2)
fd = os.open(DSP, os.O_WRONLY); setup(fd)
os.write(fd, tone(240)); time.sleep(PAUSE); os.write(fd, tone(4800))
time.sleep(0.4); stop = True; t.join(); os.close(fd)
s = array.array('h', bytes(rec[:len(rec) // 4 * 4]))
fr = [abs(s[i]) for i in range(0, len(s), 2)]
loud = [i for i, v in enumerate(fr) if v > 2048]
gap = 0; cur = 0
for v in fr[loud[0]:loud[-1] + 1]:
    cur = cur + 1 if v <= 2048 else 0
    gap = max(gap, cur)
print("played %d ms, longest gap %d ms" % (len(loud) / 48, gap / 48))
