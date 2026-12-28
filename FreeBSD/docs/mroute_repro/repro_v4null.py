#!/usr/bin/env python3
# IPv4 multicast routing: MRT_DONE from another process on the same socket
# while add_mfc(), del_mfc() or set_api_config() is past the router check.
# The kernel injection sleeps 1 s after that check.
import os
import socket
import struct
import time

MRT_INIT, MRT_DONE, MRT_ADD_MFC, MRT_DEL_MFC, MRT_API_CONFIG = \
    100, 101, 104, 105, 110
MFCCTL = struct.pack("@4s4sH32s2x", socket.inet_aton("192.0.2.2"),
                     socket.inet_aton("239.1.1.1"), 0, bytes(32))
OPS = [("MRT_DEL_MFC", MRT_DEL_MFC, MFCCTL),
       ("MRT_ADD_MFC", MRT_ADD_MFC, MFCCTL),
       ("MRT_API_CONFIG", MRT_API_CONFIG, struct.pack("@I", 0))]

for name, opt, val in OPS:
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_IGMP)
    s.setsockopt(socket.IPPROTO_IP, MRT_INIT, 1)
    pid = os.fork()
    if pid == 0:
        try:
            s.setsockopt(socket.IPPROTO_IP, opt, val)
            print(f"{name}: ok", flush=True)
        except OSError as e:
            print(f"{name}: {os.strerror(e.errno)}", flush=True)
        os._exit(0)
    time.sleep(0.3)
    s.setsockopt(socket.IPPROTO_IP, MRT_DONE, 0)
    os.waitpid(pid, 0)
    s.close()
print("REPRO-END no panic", flush=True)
