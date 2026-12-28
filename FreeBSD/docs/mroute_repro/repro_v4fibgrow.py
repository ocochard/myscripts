#!/usr/bin/env python3
# MRT_ADD_VIF while net.fibs grows.  The kernel injection sleeps 1 s
# after the unlocked router check, before the handler uses the table.
import time
from mrlib import *

a = epair()
s = router(0)
fibs = int(subprocess.run(["sysctl", "-n", "net.fibs"], capture_output=True,
                          text=True, check=True).stdout)
pid = os.fork()
if pid == 0:
    print("MRT_ADD_VIF during the net.fibs growth:",
          try_opt(s, MRT_ADD_VIF, vifctl()), flush=True)
    os._exit(0)
time.sleep(0.3)
subprocess.run(["sysctl", f"net.fibs={fibs + 1}"], check=True)
os.waitpid(pid, 0)
print("add vif 0 again:", try_opt(s, MRT_ADD_VIF, vifctl()), flush=True)
print("flags:", flags(a), flush=True)
s.close()
print("flags after close:", flags(a), flush=True)
subprocess.run(["ifconfig", a, "destroy"], check=True)
print("REPRO-END no panic", flush=True)
