# IPv4 multicast routing: nine fixes for per-FIB routers

Patch series: [ip_mroute_fib_fixes.patch](ip_mroute_fib_fixes.patch)
(10 commits on FreeBSD main 968519d9fbcd, branch `ip4mroute`). Reproducers
and fault injections: [mroute_repro/](mroute_repro/). The IPv6 series, which
found most of these bugs first, is
[ip6_mroute_pim6_fixes.md](ip6_mroute_pim6_fixes.md); read its section 1 for
the basics of multicast routing (daemon, upcalls, MFC entries, FIBs).

This document is written for a first-year computer science student: someone
who knows C and what an operating system is, but has never read the FreeBSD
network stack. Line numbers refer to `sys/netinet/ip_mroute.c` at the tip of
the branch.

## 1. Background

### 1.1 The IPv4 API

The IPv4 daemon (pimd, mrouted) opens a raw IGMP socket and sends
`setsockopt()` calls named `MRT_*` (`sys/netinet/ip_mroute.h`), handled by
`X_ip_mrouter_set()` (line 452). A **vif** (virtual interface) is the IPv4
name for a mif. Each FIB has a `struct mfctable` (line 173) with its router
socket, its vif table, a hash table of MFC entries allocated by `MRT_INIT`,
and its API flags.

### 1.2 Locks

| Lock | Type | Role |
|---|---|---|
| `mrouter_teardown` (line 142) | sx | serializes starting and stopping routers |
| `mrouter_lock` (line 149) | rwlock, `MRW_WLOCK()` / `MRW_RLOCK()` | the tables; the forwarding path takes it shared |

The order is teardown, then `mrouter_lock`.

### 1.3 Timers and a task shared by all FIBs

Some work runs outside any system call:

- `expire_upcalls_all()` (line 1692), a **callout** (kernel timer) every
  250 ms, drops upcalls the daemon never answered;
- `expire_bw_upcalls_send()` (line 2447), a callout every second, and a
  **task** run by a dedicated task queue thread (`ip_mrouter_upcall_thread()`,
  line 729), send **bandwidth upcalls**: messages to the daemon when traffic
  of an MFC entry crosses a threshold (`MRT_ADD_BW_UPCALL`);
- each "lower or equal" (LEQ) **meter** has its own callout,
  `expire_bw_meter_leq()` (line 2011), which fires once per measurement
  period.

These callouts are created with `callout_init_rw(&mrouter_lock)`: the callout
code takes `mrouter_lock` before running the handler. Two rules from
callout(9) and `sys/kern/kern_timeout.c` matter here:

- `callout_stop()` called with the lock held cancels a handler that is
  waiting for that lock;
- `callout_drain()` waits for a running handler to finish. Called with the
  lock held, it deadlocks if the handler is waiting for that lock. The
  storage of a callout may only be freed after `callout_drain()`.

There is one callout, task and queue for the whole vnet, not one per FIB.

```mermaid
flowchart TB
    subgraph vnet["one vnet"]
        C1["expire_upcalls callout<br/>every 250 ms"]
        C2["bw_upcalls callout<br/>every 1 s"]
        TQ["task queue thread"]
        subgraph tables["V_mfctables: one table per FIB"]
            T0["FIB 0 table<br/>router A"]
            T1["FIB 1 table<br/>router B"]
        end
    end
    C1 --> T0
    C1 --> T1
    C2 --> T0
    C2 --> T1
    TQ --> T0
    TQ --> T1
```

The FIB support (4c486fe40267, "ip_mroute: FIBify") made the tables per FIB,
but left the code that stops the shared callout, task and flags written as if
there were one router. Most bugs below come from that.

## 2. The problems

Each problem was repeated in a bhyve VM (4 vCPUs, `hz=100`, GENERIC with
WITNESS and INVARIANTS, `ip_mroute` loaded as a module so it can be
unloaded). The reproducers in [mroute_repro/](mroute_repro/) drive the router
socket from Python. Several races last microseconds: a test-only `pause()`
added to the kernel, never part of the patch, makes them happen every time.

### 2.1 Stopping one FIB's router stopped the others

Stopping FIB 1's router cleared `V_ip_mrouting_enabled` for all FIBs. FIB 0
stopped forwarding, and `if_detached_event()` (line 708) returned early, so
FIB 0's vifs kept pointing to destroyed interfaces. `add_vif()` takes no
reference on the interface, so this is a use after free.

| Kernel | [repro_v4fib.py](mroute_repro/repro_v4fib.py): FIB 0 upcall after FIB 1 router stopped | Stopping FIB 0's router after its epair is destroyed |
|---|---|---|
| without the fix | `False` | `panic: if_setflag: decrement non-positive refcount -559038242 for flag 512` |
| with the fix | `True` | no panic |

-559038242 is 0xdeadc0de, the pattern INVARIANTS writes into freed memory.

### 2.2 The shared task and callouts

- Stopping one router blocked the task queue, so the other FIBs sent their
  bandwidth upcalls only from the 1 s callout, up to 1 s late. Starting a
  router ran `TASK_INIT()` again on a task that could be queued, which can
  insert it twice. [repro_v4tq.py](mroute_repro/repro_v4tq.py) measures how
  late three upcalls arrive: 0.63 to 1.00 s without the fix. With it, the
  first upcall is 0.02 to 0.16 s late and the delay grows by up to 0.16 s per
  3 s period (worst run: 0.48 s for the third). That growth also shows on the
  old kernel (0.10, 0.18, 0.34 s), so it is timer drift in the VM, not this
  bug.
- The callouts kept running after every router had stopped. Unloading the
  module destroyed the lock under them, and destroying a vnet freed the
  tables before draining them. With a `pause()` widening the window
  ([repro_v4unload.py](mroute_repro/repro_v4unload.py)):

  ```
  # jail -r j2
  panic: general protection fault      (in expire_upcalls_all)
  # kldunload ip_mroute
  panic: rw_wlock() of destroyed rwlock
  ```

- Deleting an MFC entry with an LEQ meter drained the meter callout with
  `mrouter_lock` held. If the callout was waiting for the lock, neither side
  could proceed. With an injection holding the lock across one meter period
  ([repro_v4leq.py](mroute_repro/repro_v4leq.py)):
  `panic: sleeping thread holds IPv4 multicast forwarding`, from
  `_callout_stop_safe()` called by `free_bw_list()`. The mutex of the other
  meters (GEQ) was never destroyed.

  The injection also had to move the meter callout to CPU 1. All callouts
  start on CPU 0, where the 250 ms callout blocked first on the same lock,
  so the meter callout stayed pending and never ran.

### 2.3 `add_vif()` on a slot already in use

When the vif slot was taken, `add_vif()` (line 1012) returned `EADDRINUSE`
but called `if_free()` on the interface it was given, which it never held a
reference on, and left its allmulti reference set. Measured
([repro_v4vif.py](mroute_repro/repro_v4vif.py)): after the second add, the
epair was gone (`flags: gone`) and `ifconfig epair0a destroy` failed. With the
fix: `Address already in use`, the interface stays, and `ALLMULTI` is cleared
after `MRT_DONE`.

### 2.4 The unlocked router check

`X_ip_mrouter_set()` checks the router without the lock, so `MRT_DONE`, or
`MRT_INIT` from another socket, can run before the handler.

- `add_mfc()`, `del_mfc()` and `set_api_config()` then walked the hash table
  that `MRT_DONE` had freed and set to NULL
  ([repro_v4null.py](mroute_repro/repro_v4null.py)):
  `Fatal trap 12: page fault`, `fault virtual address = 0x6f8`, which is
  bucket 0xdf times 8 bytes from a NULL table.
- Other handlers changed the next router's state
  ([repro_v4stale.py](mroute_repro/repro_v4stale.py), 1 s injection after the
  check):

| Stale call from the old router | New router, without the fix | With the fix |
|---|---|---|
| `MRT_API_CONFIG` | api_config `0x200` | old router `EPERM`, api_config `0x0` |
| `MRT_ASSERT` | assert `1` | assert `0` |
| `MRT_ADD_VIF` | its own `add vif 0`: `Address already in use` | old router `EPERM`, `ok` |
| `MRT_ADD_MFC` | `del mfc` succeeds (inherited entry) | old router `EPERM`, `Can't assign requested address` |

### 2.5 `SO_SETFIB` on a router socket

`X_ip_mrouter_done()` looked up the table of the socket's current FIB. After
`SO_SETFIB`, the socket could start a second router on the new FIB, and
closing it left the first table pointing to the freed socket
([repro_v4fibmove.py](mroute_repro/repro_v4fibmove.py)):
`MRT_INIT on FIB 1 by the FIB 0 router: ok`, then
`MRT_INIT on FIB 0 after close: Address already in use`. With the fix the
second `MRT_INIT` gets `Address already in use`, and both FIBs can be routed
again after the close.

### 2.6 `MRT_INIT` failing half way

When the upcall ring allocation failed, `ip_mrouter_init()` left the hash
table allocated and the ring mutex initialized. With an injection failing the
first allocation ([repro_v4initfail.py](mroute_repro/repro_v4initfail.py)),
the next `MRT_INIT` panicked:
`panic: lock "mroute upcall buf_ring mtx" ... already initialized`. With the
fix: `Cannot allocate memory`, then `ok`.

### 2.7 Growing `net.fibs`

`ip_mroute_rtnumfibs_change()` copied the tables into a bigger array and freed
the old one after an epoch wait. Handlers that had looked up their table
before the copy (setsockopt, ioctl, sysctl, interface detach) used freed
memory. The copy also moved each vif's mutex, whose name pointer still
pointed into the freed array (`mtx_init(&vifp->v_mtx, vifp->v_mtx_name, ...)`).
With a 1 s injection after the router check
([inject_v4_add_vif_delay.diff](mroute_repro/inject_v4_add_vif_delay.diff),
[repro_v4fibgrow.py](mroute_repro/repro_v4fibgrow.py)): `MRT_ADD_VIF` in
flight returned `Operation not permitted` without the fix (the router field
was read from freed memory), `ok` with it.

## 3. The fixes

| Commit | Fix |
|---|---|
| Stay enabled while a FIB has a router | recompute `V_ip_mrouting_enabled` from all tables |
| Keep the upcall task running while a FIB has a router | initialize the task once per vnet; block and drain it only when the last router stops |
| Stop the callouts when the last router stops | stop them under the lock, drain them after dropping it; drain before freeing the tables |
| Do not drain a meter callout with the lock held | stop LEQ meters under the lock, put them on a list, drain and free them after the unlock (`free_dead_bw_meters()`, line 2184) |
| Free only the register interface when a vif is in use | `if_free()` only the interface `add_vif()` allocated, drop the allmulti reference otherwise |
| Check under the lock that the socket is still the router | each handler rechecks `mfct->router == so` under `MRW_WLOCK()` |
| Find the table of a router socket by the socket | `X_ip_mrouter_done()` searches all tables; `MRT_INIT` refuses a socket that already routes a FIB |
| Undo the table setup when the upcall ring allocation fails | free the hash table and destroy the mutex on that path |
| Keep the tables in place when the number of FIBs grows | an array of pointers to tables, as `grow_rtables()` does |
| tests/ip_mroute: Add an IPv4 test with a router per FIB | `Test1RCrissCrossINETStoppedRouter`, no pimd needed |

The LEQ meter fix is the general callout(9) pattern: stop with the lock, drain
without it, free after the drain.

```mermaid
sequenceDiagram
    participant D as del_mfc()
    participant C as meter callout
    D->>D: MRW_WLOCK()
    C->>C: fires, waits for mrouter_lock
    D->>C: callout_stop() (cancels the waiting handler)
    D->>D: move meter to V_bw_meters_dead
    D->>D: MRW_WUNLOCK()
    D->>C: callout_drain() (lock not held: cannot deadlock)
    D->>D: free the meter
```

### 3.1 Alternatives considered

- **One callout and task per FIB** would remove the "last router" logic, but
  multiplies timers and threads by the number of FIBs for no gain: the shared
  handlers already loop over the tables.
- **Hold the lock across the whole setsockopt** instead of rechecking: not
  possible, `sooptcopyin()` may sleep and `mrouter_lock` is an rwlock.
- **Look up the table under the lock** instead of the pointer array: the
  forwarding path only holds the epoch when it reads the table pointer, so a
  moved table could still be written after the copy, and the vif mutex names
  would still dangle.

### 3.2 What userland sees

- A setsockopt that loses the race with `MRT_DONE` gets `EPERM`.
  `MRT_ASSERT` still returns success to a stale caller, because
  `X_ip_mrouter_set()` ignores the result of `set_assert()`; the setting is
  refused.
- `MRT_INIT` gets `EADDRINUSE` on a socket that already routes another FIB.

### 3.3 Not fixed

- Loading the module while `net.fibs` grows in an existing vnet can race in
  `vnet_mroute_init()`, and `vnet_mroute_uninit()` loops over `V_rt_numfibs`
  where IPv6 uses `V_nmfctables`.
- After `SO_SETFIB`, `MRT_DONE` from the router socket gets `EPERM` from the
  unlocked check; only `close()` stops the router.
- A daemon racing `SO_SETFIB` against its own `MRT_ADD_VIF` can add an
  interface of the other FIB.

## 4. Tested

| Configuration | Result |
|---|---|
| each fix, before and after, with its injection where needed | tables in section 2 |
| rebased tip 8e9479b4f467, module kernel, no injection | `Test1RCrissCrossINETStoppedRouter` and the 3 IPv6 tests of the branch pass; fibgrow, fibmove, vif, task queue (0.055, 0.069, 0.120 s) and LEQ reproducers pass; dmesg clean |
| IPv4 tests that need pimd (Basic, CrissCross, MissingRouter) | skipped, pimd not installed in the VM |
| real hardware, other architectures | untested |
