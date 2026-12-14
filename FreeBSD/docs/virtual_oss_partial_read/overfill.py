# How much does an OSS device accept before write() blocks, compared to
# the buffer it advertises?  Writes silence non-blocking until EAGAIN,
# then reports GETOSPACE, GETODELAY and the accepted bytes.
# usage: overfill.py DSP RATE
import errno, fcntl, os, struct, sys, time
DSP, RATE = sys.argv[1], int(sys.argv[2])
SETFMT, CHANNELS, SPEED = 0xc0045005, 0xc0045006, 0xc0045002
GETOSPACE, GETODELAY = 0x4010500c, 0x40045017
fd = os.open(DSP, os.O_WRONLY | os.O_NONBLOCK)
for req, v in ((SETFMT, 0x10), (CHANNELS, 2), (SPEED, RATE)):
    fcntl.ioctl(fd, req, struct.pack('i', v))
frags, total, fragsize, free = struct.unpack('iiii', fcntl.ioctl(fd, GETOSPACE, b'\0' * 16))
buf = total * fragsize
acc = 0
chunk = bytes(256)
t0 = time.monotonic()
while True:
    try:
        acc += os.write(fd, chunk)
    except OSError as e:
        if e.errno != errno.EAGAIN:
            raise
        break
dt = (time.monotonic() - t0) * 1000
_, _, _, free2 = struct.unpack('iiii', fcntl.ioctl(fd, GETOSPACE, b'\0' * 16))
odelay = struct.unpack('i', fcntl.ioctl(fd, GETODELAY, b'\0' * 4))[0]
bpms = RATE * 4 / 1000
print("advertised %6d B (%5.1f ms) | accepted %6d B (%5.1f ms) in %4.1f ms | then GETOSPACE free %d, GETODELAY %d B (%5.1f ms)"
      % (buf, buf / bpms, acc, acc / bpms, dt, free2, odelay, odelay / bpms))
os.close(fd)
