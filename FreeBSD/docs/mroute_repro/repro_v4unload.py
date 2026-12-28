#!/usr/bin/env python3
# IPv4 multicast routing: start and stop a router in a vnet jail and destroy
# the jail, then start and stop one in the host and unload ip_mroute.  The
# upcall callouts must not outlive the last router.
import subprocess
import sys
import time

ROUTER = ("import socket;"
          "s=socket.socket(socket.AF_INET,socket.SOCK_RAW,socket.IPPROTO_IGMP);"
          "s.setsockopt(socket.IPPROTO_IP,100,1);"
          "s.setsockopt(socket.IPPROTO_IP,101,0)")


def sh(cmd):
    print("#", cmd, flush=True)
    subprocess.run(cmd, shell=True, check=True)


sh("kldstat -q -m ip_mroute || kldload ip_mroute")
mode = sys.argv[1] if len(sys.argv) > 1 else "both"
if mode in ("jail", "both"):
    sh("jail -c name=j2 vnet persist")
    sh(f"jexec j2 python3 -c '{ROUTER}'")
    sh("jail -r j2")
    time.sleep(3)
if mode in ("unload", "both"):
    sh(f"python3 -c '{ROUTER}'")
    sh("kldunload ip_mroute")
    time.sleep(3)
print("REPRO-END no panic", flush=True)
