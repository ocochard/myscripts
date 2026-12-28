# Helpers for the IPv6 multicast routing reproducers.
import os
import socket
import struct
import subprocess

MRT6_DONE, MRT6_ADD_MIF, MRT6_DEL_MIF = 101, 102, 103
MRT6_ADD_MFC, MRT6_DEL_MFC, MRT6_PIM, MRT6_INIT = 104, 105, 107, 108


def sin6(addr):
    return struct.pack("@BBHI16sI", 28, socket.AF_INET6, 0, 0,
                       socket.inet_pton(socket.AF_INET6, addr), 0)


MFCCTL6 = struct.pack("@28s28sH2x32s", sin6("2001:db8::2"),
                      sin6("ff0e::1:1"), 0, bytes(32))


def mif6ctl(mifi, pifi):
    return struct.pack("@HBH", mifi, 0, pifi)


def router(fib=0, init=True):
    s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)
    if fib:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_SETFIB, fib)
    if init:
        s.setsockopt(socket.IPPROTO_IPV6, MRT6_INIT, struct.pack("@i", 1))
    return s


def try_opt(s, opt, val):
    try:
        s.setsockopt(socket.IPPROTO_IPV6, opt, val)
        return "ok"
    except OSError as e:
        return os.strerror(e.errno)


def get_int(s, opt):
    return struct.unpack("@i", s.getsockopt(socket.IPPROTO_IPV6, opt, 4))[0]


def epair():
    a = subprocess.run(["ifconfig", "epair", "create"], capture_output=True,
                       text=True, check=True).stdout.strip()
    subprocess.run(["ifconfig", a, "inet6", "-ifdisabled", "up"], check=True)
    return a


def flags(ifname):
    out = subprocess.run(["ifconfig", ifname], capture_output=True,
                         text=True).stdout
    return out.split("<", 1)[1].split(">", 1)[0] if "<" in out else "gone"
