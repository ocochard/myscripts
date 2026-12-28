# Helpers for the IPv4 multicast routing reproducers.
import os
import socket
import struct
import subprocess

MRT_INIT, MRT_DONE, MRT_ADD_VIF, MRT_DEL_VIF = 100, 101, 102, 103
MRT_ADD_MFC, MRT_DEL_MFC, MRT_ASSERT, MRT_API_CONFIG = 104, 105, 107, 110
MRT_MFC_BW_UPCALL = 1 << 9
VIFADDR = "192.0.2.1"
MFCCTL = struct.pack("@4s4sH32s2x", socket.inet_aton("192.0.2.2"),
                     socket.inet_aton("239.1.1.1"), 0, bytes(32))


def vifctl(vifi=0, addr=VIFADDR):
    return struct.pack("@HBBI4s4s", vifi, 0, 1, 0, socket.inet_aton(addr),
                       bytes(4))


def router(fib=0, init=True):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_IGMP)
    if fib:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_SETFIB, fib)
    if init:
        s.setsockopt(socket.IPPROTO_IP, MRT_INIT, 1)
    return s


def try_opt(s, opt, val):
    try:
        s.setsockopt(socket.IPPROTO_IP, opt, val)
        return "ok"
    except OSError as e:
        return os.strerror(e.errno)


def get_int(s, opt):
    return struct.unpack("@I", s.getsockopt(socket.IPPROTO_IP, opt, 4))[0]


def epair():
    a = subprocess.run(["ifconfig", "epair", "create"], capture_output=True,
                       text=True, check=True).stdout.strip()
    subprocess.run(["ifconfig", a, "inet", VIFADDR + "/24", "up"], check=True)
    return a


def flags(ifname):
    out = subprocess.run(["ifconfig", ifname], capture_output=True,
                         text=True).stdout
    return out.split("<", 1)[1].split(">", 1)[0] if "<" in out else "gone"
