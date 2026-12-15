# Time from open() to the first recorded data on an OSS device, and how
# long the start of the recording is silence.  virtual_oss records
# silence while its recording device is closed, with a dither of at most
# 256 at 32 bits; the noise floor of a real microphone peaks around 10^6
# at 32 bits, so a frame under SILENT on both channels is silence.
# usage: firstread.py DSP block|wine TRIES PAUSE_S
#   block: blocking read() of one 8 ms block, like most programs
#   wine:  O_NONBLOCK, read what is there every 10 ms, like wineoss
import array, errno, fcntl, os, statistics, struct, sys, time
DSP, MODE, TRIES, PAUSE = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
SETFMT, CHANNELS, SPEED = 0xc0045005, 0xc0045006, 0xc0045002
RATE, FRAME = 48000, 8              # AFMT_S32_LE stereo
BLOCK = RATE * 8 // 1000 * FRAME    # 8 ms
WANT = RATE // 4 * FRAME            # analyse 250 ms
SILENT = 4096


def leading_silent_frames(data):
    a = array.array('i', bytes(data[:len(data) // FRAME * FRAME]))
    n = 0
    while n < len(a) // 2 and abs(a[2 * n]) < SILENT and \
            abs(a[2 * n + 1]) < SILENT:
        n += 1
    return n


first, zeros = [], []
for t in range(TRIES):
    flags = os.O_RDONLY | (os.O_NONBLOCK if MODE == 'wine' else 0)
    t0 = time.monotonic()
    fd = os.open(DSP, flags)
    for req, v in ((SETFMT, 0x1000), (CHANNELS, 2), (SPEED, RATE)):
        fcntl.ioctl(fd, req, struct.pack('i', v))
    data = bytearray()
    t1 = None
    while len(data) < WANT:
        try:
            chunk = os.read(fd, BLOCK if MODE == 'block' else 65536)
        except OSError as e:
            if e.errno != errno.EAGAIN:
                raise
            chunk = b''
        if chunk and t1 is None:
            t1 = time.monotonic()
        data.extend(chunk)
        if MODE == 'wine':
            time.sleep(0.010)
    os.close(fd)
    first.append((t1 - t0) * 1000)
    zeros.append(leading_silent_frames(data) * 1000 / RATE)
    time.sleep(PAUSE)

print("%-5s pause %.1f s: first data median %5.1f ms max %5.1f ms | "
      "silent start median %5.1f ms max %5.1f ms"
      % (MODE, PAUSE, statistics.median(first), max(first),
         statistics.median(zeros), max(zeros)))
