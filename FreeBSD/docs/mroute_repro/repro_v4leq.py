#!/usr/bin/env python3
# IPv4 multicast routing: delete an MFC entry with an LEQ meter while the
# meter's callout fires.  The kernel injection holds the lock 3.5 s in
# free_bw_list(), longer than the 3 s meter period.
import os
import socket
import struct
import subprocess
import sys
import time

MRT_INIT, MRT_ADD_VIF, MRT_ADD_MFC, MRT_DEL_MFC = 100, 102, 104, 105
MRT_API_CONFIG, MRT_ADD_BW_UPCALL = 110, 111
MRT_MFC_BW_UPCALL = 1 << 9
BW_UPCALL_UNIT_PACKETS, BW_UPCALL_LEQ = 1 << 0, 1 << 3
SRC, GRP = "192.0.2.2", "239.1.1.1"


def child():
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_IGMP)
    s.setsockopt(socket.IPPROTO_IP, MRT_INIT, 1)
    s.setsockopt(socket.IPPROTO_IP, MRT_API_CONFIG,
                 struct.pack("@I", MRT_MFC_BW_UPCALL))
    s.setsockopt(socket.IPPROTO_IP, MRT_ADD_VIF,
                 struct.pack("@HBBI4s4s", 0, 0, 1, 0,
                             socket.inet_aton("192.0.2.1"), bytes(4)))
    s.setsockopt(socket.IPPROTO_IP, MRT_ADD_MFC,
                 struct.pack("@4s4sH32s32s2x4s", socket.inet_aton(SRC),
                             socket.inet_aton(GRP), 0, bytes(32), bytes(32),
                             bytes(4)))
    s.setsockopt(socket.IPPROTO_IP, MRT_ADD_BW_UPCALL,
                 struct.pack("@4s4sIqqQQqqQQ", socket.inet_aton(SRC),
                             socket.inet_aton(GRP),
                             BW_UPCALL_UNIT_PACKETS | BW_UPCALL_LEQ,
                             3, 0, 100, 0, 0, 0, 0, 0))
    t0 = time.monotonic()
    # struct mfcctl
    s.setsockopt(socket.IPPROTO_IP, MRT_DEL_MFC,
                 struct.pack("@4s4sH32s2x", socket.inet_aton(SRC),
                             socket.inet_aton(GRP), 0, bytes(32)))
    print(f"MRT_DEL_MFC returned after {time.monotonic() - t0:.2f} s",
          flush=True)
    s.close()


if len(sys.argv) > 1:
    child()
    sys.exit(0)

a = subprocess.run(["ifconfig", "epair", "create"], capture_output=True,
                   text=True, check=True).stdout.strip()
subprocess.run(["ifconfig", a, "inet", "192.0.2.1/24", "up"], check=True)
p = subprocess.Popen([sys.executable, __file__, "child"])
try:
    p.wait(timeout=20)
    print(f"REPRO-END child exit {p.returncode}", flush=True)
except subprocess.TimeoutExpired:
    out = subprocess.run(["procstat", "-kk", str(p.pid)], capture_output=True,
                         text=True).stdout
    print(out, flush=True)
    print("REPRO-END DEADLOCK: MRT_DEL_MFC still blocked after 20 s",
          flush=True)
    os._exit(0)
