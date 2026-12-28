#!/usr/bin/env python3
# MRT6_ADD_MIF while net.fibs grows.  The kernel injection sleeps 1 s
# after the unlocked router check, before the handler uses the table.
import time
from mrlib6 import *

a = epair()
pifi = socket.if_nametoindex(a)
s = router(0)
fibs = int(subprocess.run(["sysctl", "-n", "net.fibs"], capture_output=True,
                          text=True, check=True).stdout)
pid = os.fork()
if pid == 0:
    print("MRT6_ADD_MIF during the net.fibs growth:",
          try_opt(s, MRT6_ADD_MIF, mif6ctl(0, pifi)), flush=True)
    os._exit(0)
time.sleep(0.3)
subprocess.run(["sysctl", f"net.fibs={fibs + 1}"], check=True)
os.waitpid(pid, 0)
print("add mif 0 again:", try_opt(s, MRT6_ADD_MIF, mif6ctl(0, pifi)),
      flush=True)
print("flags:", flags(a), flush=True)
s.close()
print("flags after close:", flags(a), flush=True)
subprocess.run(["ifconfig", a, "destroy"], check=True)
print("REPRO-END no panic", flush=True)
