# read 1 s of 32-bit stereo 48 kHz from DSP, print wall time and peak level
import array, fcntl, os, struct, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY)
for req, v in ((0xc0045005, 0x1000), (0xc0045006, 2), (0xc0045002, 48000)):
    fcntl.ioctl(fd, req, struct.pack('i', v))
t0 = time.monotonic(); d = b''
while len(d) < 48000 * 8:
    d += os.read(fd, 3072)
a = array.array('i', d[:48000 * 8])
print("1 s read in %.3f s, peak %d" % (time.monotonic() - t0, max(abs(x) for x in a)))
