#!/usr/bin/env python3
# The kernel injection fails the first upcall ring allocation.
from mrlib import *

for n in (1, 2):
    s = router(init=False)
    print(f"MRT_INIT {n}:", try_opt(s, MRT_INIT, struct.pack("@i", 1)),
          flush=True)
    s.close()
print("REPRO-END no panic", flush=True)
