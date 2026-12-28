#!/usr/bin/env python3
# A router socket moved to another FIB with SO_SETFIB, then closed.
from mrlib6 import *

s = router(0)
s.setsockopt(socket.SOL_SOCKET, socket.SO_SETFIB, 1)
print("MRT6_INIT on FIB 1 by the FIB 0 router:", try_opt(s, MRT6_INIT,
      struct.pack("@i", 1)), flush=True)
s.close()
for fib in (0, 1):
    t = router(fib, init=False)
    print(f"MRT6_INIT on FIB {fib} after close:",
          try_opt(t, MRT6_INIT, struct.pack("@i", 1)), flush=True)
    t.close()

s = router(0)
s.setsockopt(socket.SOL_SOCKET, socket.SO_SETFIB, 1)
s.close()
t = router(0, init=False)
print("MRT6_INIT on FIB 0 after closing a router moved to FIB 1:",
      try_opt(t, MRT6_INIT, struct.pack("@i", 1)), flush=True)
t.close()
print("REPRO-END no panic", flush=True)
