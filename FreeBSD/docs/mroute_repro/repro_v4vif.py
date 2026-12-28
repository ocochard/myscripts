#!/usr/bin/env python3
# Adding a vif twice on the same index must leave the interface alone.
import subprocess
import time
from mrlib import *

a = epair()
s = router()
print("add vif 0:", try_opt(s, MRT_ADD_VIF, vifctl()), flush=True)
print("add vif 0 again:", try_opt(s, MRT_ADD_VIF, vifctl()), flush=True)
print("flags:", flags(a), flush=True)
s.setsockopt(socket.IPPROTO_IP, MRT_DONE, 0)
print("flags after MRT_DONE:", flags(a), flush=True)
s.close()
time.sleep(1)
subprocess.run(["ifconfig", a, "destroy"], check=True)
for _ in range(3):
    b = epair()
    subprocess.run(["ifconfig", b, "destroy"], check=True)
print("REPRO-END no panic", flush=True)
