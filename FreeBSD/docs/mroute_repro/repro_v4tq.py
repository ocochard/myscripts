#!/usr/bin/env python3
# IPv4 multicast routing: after the router of FIB 1 stops, measure how late
# the bandwidth upcalls of a LEQ meter of FIB 0 reach its router.  The task
# sends them at once; the 1 s callout alone sends them up to 1 s late.
import select
import socket
import struct
import subprocess
import time

MRT_INIT, MRT_DONE, MRT_ADD_VIF, MRT_ADD_MFC = 100, 101, 102, 104
MRT_API_CONFIG, MRT_ADD_BW_UPCALL = 110, 111
MRT_MFC_BW_UPCALL = 1 << 9
BW_UPCALL_UNIT_PACKETS, BW_UPCALL_LEQ = 1 << 0, 1 << 3
IGMPMSG_BW_UPCALL = 4
SRC, GRP = "192.0.2.2", "239.1.1.1"


def router(fib):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_IGMP)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_SETFIB, fib)
    s.setsockopt(socket.IPPROTO_IP, MRT_INIT, 1)
    return s


a = subprocess.run(["ifconfig", "epair", "create"], capture_output=True,
                   text=True, check=True).stdout.strip()
subprocess.run(["ifconfig", a, "inet", "192.0.2.1/24", "up"], check=True)

s0 = router(0)
s0.setsockopt(socket.IPPROTO_IP, MRT_API_CONFIG,
              struct.pack("@I", MRT_MFC_BW_UPCALL))
s0.setsockopt(socket.IPPROTO_IP, MRT_ADD_VIF,
              struct.pack("@HBBI4s4s", 0, 0, 1, 0,
                          socket.inet_aton("192.0.2.1"), bytes(4)))
# struct mfcctl2
s0.setsockopt(socket.IPPROTO_IP, MRT_ADD_MFC,
              struct.pack("@4s4sH32s32s2x4s", socket.inet_aton(SRC),
                          socket.inet_aton(GRP), 0, bytes(32), bytes(32),
                          bytes(4)))

s1 = router(1)
s1.setsockopt(socket.IPPROTO_IP, MRT_DONE, 0)
s1.close()
# MRT_INIT restarted the 1 s callout: put the meter half a period after it.
time.sleep(0.5)

# struct bw_upcall: at most 100 packets in 3 s, so it fires every 3 s.
s0.setsockopt(socket.IPPROTO_IP, MRT_ADD_BW_UPCALL,
              struct.pack("@4s4sIqqQQqqQQ", socket.inet_aton(SRC),
                          socket.inet_aton(GRP),
                          BW_UPCALL_UNIT_PACKETS | BW_UPCALL_LEQ,
                          3, 0, 100, 0, 0, 0, 0, 0))
t0 = time.monotonic()
delays = []
while len(delays) < 3:
    assert select.select([s0], [], [], 10)[0], "no bandwidth upcall"
    msg = s0.recv(4096)
    if msg[8] == IGMPMSG_BW_UPCALL and msg[9] == 0:
        late = time.monotonic() - t0 - 3 * (len(delays) + 1)
        delays.append(late)
        print(f"bw upcall {len(delays)} late by {late:.3f} s", flush=True)
print(f"REPRO-END max late {max(delays):.3f} s", flush=True)
s0.close()
subprocess.run(["ifconfig", a, "destroy"], check=True)
