# Blocking OSS writer (tone, CHUNK frames per write) + loopback recorder.
# Counts silent runs >= 1 ms in the loopback after first sound.
# usage: blockwriter.py DSP LOOP SECONDS RATE CHUNK
import array, fcntl, math, os, struct, sys, threading, time
DSP, LOOP, SECS, RATE, CHUNK = sys.argv[1], sys.argv[2], float(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
SETFMT, CHANNELS, SPEED = 0xc0045005, 0xc0045006, 0xc0045002
def setup(fd, rate):
    for req, v in ((SETFMT, 0x10), (CHANNELS, 2), (SPEED, rate)):
        fcntl.ioctl(fd, req, struct.pack('i', v))
rec = bytearray(); stop = False
def recorder():
    fd = os.open(LOOP, os.O_RDONLY); setup(fd, 48000)
    while not stop:
        rec.extend(os.read(fd, 1920))
    os.close(fd)
t = threading.Thread(target=recorder); t.start(); time.sleep(0.2)
fd = os.open(DSP, os.O_WRONLY); setup(fd, RATE)
n = 0; end = time.time() + SECS
while time.time() < end:
    a = array.array('h')
    for i in range(CHUNK):
        v = int(8000 * math.sin(2 * math.pi * 440 * (n + i) / RATE))
        a.extend((v, v))
    n += CHUNK
    os.write(fd, a.tobytes())
os.close(fd); time.sleep(0.3); stop = True; t.join()
s = array.array('h', bytes(rec[:len(rec) // 4 * 4]))
fr = [abs(s[i]) for i in range(0, len(s), 2)]
first = next((i for i, v in enumerate(fr) if v > 1), None)
if first is None:
    print("sound NO"); sys.exit()
last = max(i for i, v in enumerate(fr) if v > 1)
runs = 0; cur = 0; tot = 0
for v in fr[first:last + 1]:
    if v <= 1:
        cur += 1
    else:
        if cur >= 48: runs += 1; tot += cur
        cur = 0
print("sound yes | silent runs %3d, %5d ms of %5d ms" % (runs, tot / 48, (last - first) / 48))
