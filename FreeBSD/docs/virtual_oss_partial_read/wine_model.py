#!/usr/bin/env python3
"""Model of a Windows game under Wine's wineoss writing to an OSS device.

The application owns a buffer of APP_BUF frames and adds APP_STEP frames at
a time when that much is free (XAudio2-style).  Every 10 ms a Wine-like
thread polls SNDCTL_DSP_GETOSPACE, works out how much OSS played, frees
that from the application buffer and writes the new frames, as
oss_write_data() does.  A constant tone is played; the loopback device is
recorded and runs of silence (>= 1 ms) are counted after the first sound.

usage: wine_model.py DSP LOOP SECONDS
"""
import array, fcntl, math, os, struct, sys, threading, time

DSP, LOOP, SECS = sys.argv[1], sys.argv[2], float(sys.argv[3])
RATE, CH, BPF = 44100, 2, 4          # s16le stereo
APP_BUF, APP_STEP = 1323, 441        # 30 ms, 10 ms at 44.1 kHz
PERIOD = 0.010

SETFMT, CHANNELS, SPEED = 0xc0045005, 0xc0045006, 0xc0045002
GETOSPACE = 0x4010500c


def setup(fd, rate):
    for req, v in ((SETFMT, 0x10), (CHANNELS, CH), (SPEED, rate)):
        fcntl.ioctl(fd, req, struct.pack('i', v))


rec = bytearray()
stop = False


def recorder():
    fd = os.open(LOOP, os.O_RDONLY)
    setup(fd, 48000)
    while not stop:
        rec.extend(os.read(fd, 1920))
    os.close(fd)


t = threading.Thread(target=recorder)
t.start()
time.sleep(0.2)

fd = os.open(DSP, os.O_WRONLY | os.O_NONBLOCK)
setup(fd, RATE)
frag, total, fsize, free = struct.unpack('4i', fcntl.ioctl(fd, GETOSPACE, b'\0' * 16))
oss_buf = free
tone = array.array('h', [int(8000 * math.sin(2 * math.pi * 441 * i / RATE))
                         for i in range(APP_STEP) for _ in range(CH)]).tobytes()

held = 0          # frames in the application buffer, incl. those in OSS
in_oss = 0        # frames Wine believes are in OSS
writes = stalls = 0
end = time.monotonic() + SECS
nxt = time.monotonic()
while time.monotonic() < end:
    free = struct.unpack('4i', fcntl.ioctl(fd, GETOSPACE, b'\0' * 16))[3]
    now_in = max(0, (oss_buf - free) // BPF)
    now_in = min(now_in, in_oss)
    advanced = min(in_oss - now_in, held)
    held -= advanced
    in_oss = now_in
    while held + APP_STEP <= APP_BUF:     # application refills by steps
        held += APP_STEP
    new = held - in_oss
    if new > 0:
        n = min(new, free // BPF)
        if n > 0:
            data = (tone * (n // APP_STEP + 1))[:n * BPF]
            try:
                w = os.write(fd, data) // BPF
            except BlockingIOError:
                w = 0
            in_oss += w
            writes += 1
        else:
            stalls += 1
    else:
        stalls += 1
    nxt += PERIOD
    time.sleep(max(0, nxt - time.monotonic()))

stop = True
t.join()
os.close(fd)

a = array.array('h', bytes(rec[:len(rec) // 4 * 4]))
L, R = a[0::2], a[1::2]
first = next((i for i in range(len(L)) if L[i] or R[i]), None)
runs, run, silent = 0, 0, 0
span = 0
if first is not None:
    # stop 50 ms before the end: the writer stops with the recorder
    last = len(L) - 2400
    span = last - first
    for i in range(first, last):
        if L[i] == 0 and R[i] == 0:
            run += 1
        else:
            if run >= 48:
                runs += 1
                silent += run
            run = 0
    if run >= 48:
        runs += 1
        silent += run
print('frag %d x %d B | sound %s | silent runs %3d, %5.0f ms of %5.0f ms '
      '(%4.1f%%)' % (total, fsize, 'yes' if first is not None else 'NO ',
          runs, silent / 48, span / 48, 100.0 * silent / span if span else 100))
