#!/usr/bin/env python3
# A handler past the unlocked router check while its router stops and
# another socket starts a router on the same FIB.  The kernel injection
# sleeps 1 s after the check.
import time
from mrlib6 import *

a = epair()
pifi = socket.if_nametoindex(a)


def check(name, b):
    if name == "MRT6_PIM":
        return f"new router pim {get_int(b, MRT6_PIM)}"
    if name == "MRT6_ADD_MIF":
        return "new router add mif 0: " + try_opt(b, MRT6_ADD_MIF,
                                                  mif6ctl(0, pifi))
    if name == "MRT6_ADD_MFC":
        return "new router del mfc: " + try_opt(b, MRT6_DEL_MFC, MFCCTL6)
    return ""


OPS = [("MRT6_PIM", MRT6_PIM, struct.pack("@i", 1)),
       ("MRT6_ADD_MIF", MRT6_ADD_MIF, mif6ctl(0, pifi)),
       ("MRT6_ADD_MFC", MRT6_ADD_MFC, MFCCTL6)]
for name, opt, val in OPS:
    s = router()
    pid = os.fork()
    if pid == 0:
        print(f"{name} from the old router: {try_opt(s, opt, val)}",
              flush=True)
        os._exit(0)
    time.sleep(0.3)
    s.setsockopt(socket.IPPROTO_IPV6, MRT6_DONE, 0)
    b = router()
    os.waitpid(pid, 0)
    print(f"{name}: {check(name, b)}", flush=True)
    b.close()
    s.close()
print("flags:", flags(a), flush=True)
subprocess.run(["ifconfig", a, "destroy"], check=True)
print("REPRO-END no panic", flush=True)
