#!/usr/bin/env python3
# A handler past the unlocked router check while its router stops and
# another socket starts a router on the same FIB.  The kernel injection
# sleeps 1 s after the check.
import time
from mrlib import *

a = epair()


def check(name, b):
    if name == "MRT_API_CONFIG":
        return f"new router api_config {get_int(b, MRT_API_CONFIG):#x}"
    if name == "MRT_ASSERT":
        return f"new router assert {get_int(b, MRT_ASSERT)}"
    if name == "MRT_ADD_VIF":
        return "new router add vif 0: " + try_opt(b, MRT_ADD_VIF, vifctl())
    if name == "MRT_ADD_MFC":
        return "new router del mfc: " + try_opt(b, MRT_DEL_MFC, MFCCTL)
    return ""


OPS = [("MRT_API_CONFIG", MRT_API_CONFIG, struct.pack("@I", MRT_MFC_BW_UPCALL)),
       ("MRT_ASSERT", MRT_ASSERT, struct.pack("@i", 1)),
       ("MRT_ADD_VIF", MRT_ADD_VIF, vifctl()),
       ("MRT_ADD_MFC", MRT_ADD_MFC, MFCCTL)]
for name, opt, val in OPS:
    s = router()
    pid = os.fork()
    if pid == 0:
        print(f"{name} from the old router: {try_opt(s, opt, val)}",
              flush=True)
        os._exit(0)
    time.sleep(0.3)
    s.setsockopt(socket.IPPROTO_IP, MRT_DONE, 0)
    b = router()
    os.waitpid(pid, 0)
    print(f"{name}: {check(name, b)}", flush=True)
    b.close()
    s.close()
print("flags:", flags(a), flush=True)
subprocess.run(["ifconfig", a, "destroy"], check=True)
print("REPRO-END no panic", flush=True)
