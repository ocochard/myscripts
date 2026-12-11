# Write FRAMES of tone at 48 kHz once, keep the device open, measure how
# much of it comes out of the loopback.  usage: tail.py DSP LOOP FRAMES
import array, fcntl, math, os, struct, sys, threading, time
DSP, LOOP, FR = sys.argv[1], sys.argv[2], int(sys.argv[3])
def setup(fd):
    for req, v in ((0xc0045005, 0x10), (0xc0045006, 2), (0xc0045002, 48000)):
        fcntl.ioctl(fd, req, struct.pack('i', v))
rec = bytearray(); stop = False
def recorder():
    fd = os.open(LOOP, os.O_RDONLY); setup(fd)
    while not stop:
        rec.extend(os.read(fd, 1920))
t = threading.Thread(target=recorder); t.start(); time.sleep(0.2)
fd = os.open(DSP, os.O_WRONLY); setup(fd)
a = array.array('h')
for i in range(FR):
    v = int(8000 * math.sin(2 * math.pi * 440 * i / 48000)) or 1
    a.extend((v, v))
os.write(fd, a.tobytes()); time.sleep(0.5)
stop = True; t.join(); os.close(fd)
s = array.array('h', bytes(rec[:len(rec) // 4 * 4]))
print("written %d ms, played %d ms" % (FR / 48, sum(1 for i in range(0, len(s), 2) if abs(s[i]) > 1) / 48))
