#!/usr/bin/env python3
# IPv4 multicast routing: stopping the router of FIB 1 must not disable
# forwarding for FIB 0, nor leave FIB 0's vif on a destroyed interface.
import socket
import struct
import subprocess
import select
import time

MRT_INIT, MRT_DONE, MRT_ADD_VIF = 100, 101, 102
SO_SETFIB = 0x1014
IGMPMSG_NOCACHE = 1


def sh(cmd):
    print("#", cmd, flush=True)
    return subprocess.run(cmd, shell=True, check=True, capture_output=True,
                          text=True).stdout.strip()


def router(fib):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_IGMP)
    s.setsockopt(socket.SOL_SOCKET, SO_SETFIB, fib)
    s.setsockopt(socket.IPPROTO_IP, MRT_INIT, 1)
    return s


def send_from_jail(group):
    code = ("import socket;"
            "s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);"
            "s.setsockopt(socket.IPPROTO_IP,socket.IP_MULTICAST_IF,"
            "socket.inet_aton('192.0.2.2'));"
            "s.setsockopt(socket.IPPROTO_IP,socket.IP_MULTICAST_TTL,5);"
            f"s.sendto(b'x',('{group}',1234))")
    subprocess.run(["jexec", "j", "python3", "-c", code], check=True)


def upcall(s, group, timeout=3):
    deadline = time.monotonic() + timeout
    while (remaining := deadline - time.monotonic()) > 0:
        if not select.select([s], [], [], remaining)[0]:
            break
        msg = s.recv(2048)
        # struct igmpmsg overlays the IP header of the packet.
        if msg[8] == IGMPMSG_NOCACHE and msg[16:20] == socket.inet_aton(group):
            return True
    return False


a = sh("ifconfig epair create")
b = a[:-1] + "b"
sh(f"ifconfig {a} inet 192.0.2.1/24 up")
sh("jail -c name=j vnet persist")
sh(f"ifconfig {b} vnet j")
sh(f"jexec j ifconfig {b} inet 192.0.2.2/24 up")

s0 = router(0)
vifctl = struct.pack("@HBBI4s4s", 0, 0, 1, 0, socket.inet_aton("192.0.2.1"),
                     bytes(4))
s0.setsockopt(socket.IPPROTO_IP, MRT_ADD_VIF, vifctl)

send_from_jail("239.1.1.1")
print("FIB 0 upcall before FIB 1 router:", upcall(s0, "239.1.1.1"), flush=True)

s1 = router(1)
s1.setsockopt(socket.IPPROTO_IP, MRT_DONE, 0)
s1.close()

send_from_jail("239.1.1.2")
print("FIB 0 upcall after FIB 1 router stopped:", upcall(s0, "239.1.1.2"),
      flush=True)

sh("jail -r j")
sh(f"ifconfig {a} destroy")
time.sleep(2)
print("FIB 0 MRT_DONE after the vif interface was destroyed", flush=True)
s0.setsockopt(socket.IPPROTO_IP, MRT_DONE, 0)
print("REPRO-END no panic", flush=True)
