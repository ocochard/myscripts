# Identity playback filter on CTL, write FRAMES once, count played frames.
# usage: filtertail.py DSP LOOP CTL FILTER_SIZE FRAMES
import array, ctypes, fcntl, os, struct, sys, threading, time
DSP, LOOP, CTL, FS, FR = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
SET_TX_DEV_FIR = 0xc0000000 | (24 << 16) | (ord('O') << 8) | 37
ident = (ctypes.c_double * FS)(); ident[0] = 1.0
cfd = os.open(CTL, os.O_RDWR)
for ch in (0, 1):
    fcntl.ioctl(cfd, SET_TX_DEV_FIR, bytearray(struct.pack('iii4xQ', 0, ch, FS, ctypes.addressof(ident))))
os.close(cfd)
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
os.write(fd, array.array('h', [4096] * (2 * FR)).tobytes()); time.sleep(0.5)
stop = True; t.join(); os.close(fd)
s = array.array('h', bytes(rec[:len(rec) // 4 * 4]))
print("written %d, played %d frames" % (FR, sum(1 for i in range(0, len(s), 2) if s[i] > 2048)))
