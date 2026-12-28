# IPv6 multicast routing: fifteen fixes found by a PIM6 daemon

Patch series: [ip6_mroute_pim6_fixes.patch](ip6_mroute_pim6_fixes.patch)
(15 commits on FreeBSD main 968519d9fbcd, branch `ip6mroute`), pull request
<https://ron-dev.freebsd.org/FreeBSD/src/pulls/142>. Reproducers and fault
injections: [mroute_repro/](mroute_repro/). The IPv4 counterpart is
[ip_mroute_fib_fixes.md](ip_mroute_fib_fixes.md).

This document is written for a first-year computer science student: someone
who knows C and what an operating system is, but has never read the FreeBSD
network stack. Line numbers refer to `sys/netinet6/ip6_mroute.c` at the tip
of the branch.

## 1. Background

### 1.1 Multicast routing

A multicast packet goes to a group address (`ff05::1`, for example) instead
of one host. A multicast router copies each packet to every interface where a
receiver joined the group. The work is split in two:

- a **daemon** in userland (pim6sd, pimd, or the PIM6 daemon that found these
  bugs) runs the routing protocol, PIM, and decides where packets go;
- the **kernel** forwards packets with the decisions the daemon installed.

The daemon talks to the kernel through one raw ICMPv6 socket, with
`setsockopt()` calls named `MRT6_*` (`sys/netinet6/ip6_mroute.h`). The handler
is `X_ip6_mrouter_set()` (line 419):

| Option | What it does | Handler |
|---|---|---|
| `MRT6_INIT` | this socket becomes "the router" | `ip6_mrouter_init()`, line 617 |
| `MRT6_ADD_MIF` / `MRT6_DEL_MIF` | add or remove a multicast interface | `add_m6if()` line 777, `del_m6if()` line 977 |
| `MRT6_ADD_MFC` / `MRT6_DEL_MFC` | install or remove a forwarding entry | `add_m6fc()` line 1006 |
| `MRT6_PIM` | enable PIM processing | `set_pim6()` line 597 |
| `MRT6_DONE` (or `close()`) | stop routing, empty the tables | `X_ip6_mrouter_done()` line 666 |

A **mif** (multicast interface) is a slot in a table of up to `MAXMIFS`
interfaces. For each mif the kernel calls `if_allmulti(ifp, 1)`, so the
interface receives all multicast traffic, and `if_allmulti(ifp, 0)` when the
mif goes away. An **MFC entry** (multicast forwarding cache) says: packets from
source S to group G arriving on mif P go out on this set of mifs.

When a packet has no MFC entry, the kernel sends a copy to the daemon (an
**upcall**, `socket_send()` line 1228) and waits for the daemon to install the
entry.

### 1.2 The register mif and PIM Registers

In PIM sparse mode, the first router near a sender wraps each packet in a PIM
**Register** message and unicasts it to a central router, the RP. The kernel
models this with a fake interface, the **register mif** (flag `MIFF_REGISTER`),
backed by an `ifnet` named `register_mif0`:

- a packet "sent" on the register mif goes up to the daemon
  (`register_send()`, line 1894), which builds the Register;
- a Register received from the network is unwrapped by `pim6_input()`
  (line 1981) and the inner packet is injected as if it had arrived on
  `register_mif0`.

### 1.3 Tables per FIB

FreeBSD can have several routing tables, called FIBs (`sysctl net.fibs`). A
socket belongs to one FIB (`SO_SETFIB`). Since 0bb9c2b665d9 ("ip6_mroute:
FIBify"), each FIB has its own `struct mf6ctable` (line 192): its router
socket, its mif table, its hash table of MFC entries, and its PIM setting.
`somfctable(so)` (line 410) returns the table of the socket's FIB.

### 1.4 Locks, sleeping and the epoch

Three locks protect this state:

| Lock | Type | Protects |
|---|---|---|
| `mrouter6` (line 174) | sx, may sleep while held | starting and stopping routers |
| `MIF6` (line 291) | mutex | the mif tables |
| `MFC6` (line 182) | mutex | the MFC hash tables, the router pointer, `pim` |

The order is mrouter6, then MIF6, then MFC6. A **mutex** may not be held
across a call that sleeps: `malloc(M_WAITOK)`, `if_alloc()`, `if_attach()`,
`if_detach()` and `if_allmulti()` can all sleep. WITNESS, the kernel's lock
checker, reports such a sleep and any lock order reversal.

The forwarding path (`X_ip6_mforward()`, line 1263) runs inside the **net
epoch**: memory freed by another thread is only reclaimed after every CPU has
left the epoch (`NET_EPOCH_WAIT()`).

### 1.5 Interface departure

When an interface goes away, `if_detach()` runs the `ifnet_departure_event`
handlers. `ip6_mrouter_ifdetach()` (line 2165) is ours: it takes the MIF6 lock
and removes every mif that uses the departing interface.

### 1.6 Delayed checksums

To save CPU, a sender may leave the UDP checksum for the network card to
compute ("checksum offload"). The mbuf then carries `CSUM_DELAY_DATA_IPV6` in
`m_pkthdr.csum_flags`, and `m_pkthdr.csum_data` holds the offset of the
checksum field (6 for UDP). Code that sends the packet somewhere that will not
compute it must call `in6_delayed_cksum()` first. `ip6_mloopback()`
(`sys/netinet6/ip6_output.c:3130`) loops a copy of a locally sent multicast
packet back to the stack and overwrites `csum_data` with 0xffff, meaning
"already valid", while keeping the delayed flag.

```mermaid
flowchart LR
    D["PIM6 daemon<br/>raw socket"] -- "MRT6_* setsockopt" --> T["mf6ctable<br/>(one per FIB)<br/>mifs, MFC, pim"]
    T -- "upcall / register copy" --> D
    I["input interface"] -- "X_ip6_mforward()" --> T
    T -- "phyint_send()" --> O["output interfaces"]
    T -- "register_send()" --> D
    N["Register from network"] -- "pim6_input()" --> R["register_mif0"] --> T
```

## 2. The problems

Each problem below was seen running the daemon, then repeated in a bhyve VM
(4 vCPUs, `hz=100`, a GENERIC kernel with WITNESS and INVARIANTS). The tests
are in `tests/sys/netinet/ip_mroute.py`; the daemon used by the tests is
`tests/sys/netinet/ip6_mrouted.c`, which the last commit extends with a
command mode on stdin (`add`, `addreg`, `del`, `pim`, `getpim`, `done`).

### 2.1 Panics around the register interface

**Register received with no register ifnet.** A new table is zeroed, so its
`register_mif` was 0 instead of -1 ("none"). `add_m6if()` then believed the
register interface already existed and gave the mif a NULL `ifnet`. In the
test, `addreg 2` returned `ok` but `register_mif0` did not exist:
`assert self.iface_flags("register_mif0") is not None` failed. The first
Register received then hands that NULL `ifnet` to `if_simloop()`.
`Test1RRegisterINET6` sends one Register from a host; on main 968519d9fbcd
(module kernel with INVARIANTS):

```
panic: netisr_queue_src:1085 rcvif == NULL: m=0xfffff8011cca4600
netisr_queue_src() at netisr_queue_src+0x111
if_simloop() at if_simloop+0x133
pim6_input() at pim6_input+0x218
encap_input() at encap_input+0xf6
encap6_input() at encap6_input+0x26
ip6_input() at ip6_input+0xbf0
```

Without INVARIANTS the `KASSERT` is gone and the NULL pointer is used later
on the netisr path; that kernel was not run.

**Removing the register mif.** `del_m6if_locked()` called `if_detach()` with
the MIF6 lock held. `if_detach()` ran our departure handler, which took the
same lock:

```
panic: _mtx_lock_sleep: recursed on non-recursive mutex IPv6 multicast interfaces
```

Without INVARIANTS the mutex code does not check for recursion, so the
handler went on and removed the mif a second time:
`panic: register_mif0: interface is not on the active list` (stack in the
commit message).

**Two register mifs.** A second `MIFF_REGISTER` mif shared `register_if` with
the first, and deleting either freed it while the other still pointed to it.
Measured: `assert mrouted.cmd("addreg 3") == "error 48"` failed with `'ok'`.

### 2.2 Sleeping with a mutex held

`add_m6if()` called `if_alloc()`, `if_attach()` and `if_allmulti()` with MIF6
held. WITNESS printed the sleep (`witness_warn` from `if_alloc_domain()` in
`X_ip6_mrouter_set()`). `X_ip6_mrouter_done()` read the mif table and called
`if_allmulti()` without the lock, racing with `ip6_mrouter_ifdetach()`.
Stopping a router with a register mif made WITNESS report a lock order
reversal: `if_detach()` takes `ifnet_detach_sx`, which is ordered before
`mrouter6`.

### 2.3 Wrong flags and checksums on forwarded packets

- `phyint_send()` cleared the protocol flags on the packet it was given, but
  sent a copy with the flags still set. `M_LOOP` has the same value as
  `M_BRIDGE_INJECT` for `ether_input()`, so an epair(4) peer panicked:
  `panic: ether_input_internal: if_bridge not loaded!`
- A packet with a delayed checksum was sent by `phyint_send()` to an
  interface without offload, and passed by `register_send()` to the daemon,
  without the checksum computed. Measured on the receiver: tcpdump
  `[bad udp cksum 0x2ced -> 0xcde9!]`, and the daemon's register copy
  `wholepkt udp sum bad`.
- A locally sent packet looped back by `ip6_mloopback()` and forwarded to an
  interface with offload kept `csum_data = 0xffff`, which the driver read as
  the checksum offset. Measured through a tap(4) interface with a virtio-net
  header: `assert csum_offset == 6` failed with `65535`.

### 2.4 One FIB disturbing another

- Stopping the router of FIB 1 cleared `V_ip6_mrouting_enabled` for every
  FIB: FIB 0 stopped forwarding, and its mifs kept pointing to destroyed
  interfaces.
- `MRT6_PIM` was one global variable. Measured: after FIB 1's router stopped,
  FIB 0's `getpim` returned `'pim 0'` instead of `'pim 1'`.
- `X_ip6_mrouter_done()` found the table by the socket's *current* FIB. After
  `SO_SETFIB`, closing the router socket left the old table pointing to the
  freed socket, and upcalls later used it.

### 2.5 Races with the router check and with `net.fibs`

- `X_ip6_mrouter_set()` checks "is this socket the router?" without a lock.
  `MRT6_DONE`, or `MRT6_INIT` from another socket, can run in between. The
  handler then changed the new router's table.
- Growing `net.fibs` copied every table into a new array and freed the old
  one. A handler that had looked up its table before the copy used freed
  memory, and a forwarding thread or mif change could write to the old copy,
  so the write was lost.

Both races last microseconds, so the reproducers widen them with a test-only
`pause()` after the unlocked check
([inject_v6_setsockopt_delay.diff](mroute_repro/inject_v6_setsockopt_delay.diff)):

| Reproducer | Without the fix | With the fix |
|---|---|---|
| [repro_v6stale.py](mroute_repro/repro_v6stale.py): old router's `MRT6_PIM` | old router `ok`, new router `pim 1` | old router `Operation not permitted`, new router `pim 0` |
| same, `MRT6_ADD_MIF` | new router's `add mif 0`: `Address already in use` | old router `EPERM`, new router `ok` |
| same, `MRT6_ADD_MFC` | new router's `del mfc`: `ok` (inherited entry) | old router `EPERM`, `Can't assign requested address` |
| [repro_v6fibmove.py](mroute_repro/repro_v6fibmove.py): `MRT6_INIT` on FIB 0 after closing a router moved to FIB 1 | `Address already in use` | `ok` |
| [repro_v6fibgrow.py](mroute_repro/repro_v6fibgrow.py): `MRT6_ADD_MIF` while `net.fibs` grows | `Operation not permitted` (router read from freed memory) | `ok` |

## 3. The fixes

The commits, oldest first. Each one fixes one bug.

| Commit | Fix |
|---|---|
| Drop the lock before the sleeping parts of removing a mif | `del_m6if_locked()` returns the interface to leave and the register ifnet to destroy; callers do it after dropping MIF6 |
| Initialize register_mif in a new table | set it to -1 when a table is created |
| Clear the protocol flags of the mbuf that is sent | call `m_clrprotoflags()` on the copy |
| Compute delayed checksums before sending a copy | `copy_with_cksum()` (line 1758) makes a full copy and computes the checksum |
| Do not sleep with the lock held when adding a mif | take an ifnet reference, do the sleeping parts first, then recheck under the lock |
| Allow only one register mif per table | the second one gets `EADDRINUSE` |
| Empty the mif table under the lock when stopping | collect the interfaces under MIF6, call `if_allmulti()` after |
| Stay enabled while a FIB has a router | recompute the flag from all tables |
| Make the PIM setting per FIB | `pim` moves into `struct mf6ctable` |
| Destroy the register interface without mrouter6 | `if_detach()` runs after `mrouter6` is dropped |
| Restore the checksum offset of a looped-back packet | reset `csum_data` to the UDP checksum offset |
| Check under the lock that the socket is still the router | each handler rechecks `mfct->router == so` under MIF6 or MFC6 |
| Find the table of a router socket by the socket | `X_ip6_mrouter_done()` searches all tables; `MRT6_INIT` refuses a socket that already routes a FIB |
| Keep the tables in place when the number of FIBs grows | an array of pointers to tables, as `grow_rtables()` does for route tables |
| tests/ip_mroute: Add mif, FIB, checksum and Register tests | 11 IPv6 tests, `ip6_mrouted -c` |

The core of the last kernel fix, the pattern used by
`sys/net/route/route_tables.c:grow_rtables()`:

```c
static struct mf6ctable *
fibmfctable(int fib)
{
	struct epoch_tracker et;
	struct mf6ctable *mfct;

	NET_EPOCH_ENTER(et);
	mfct = V_mfctables[fib];	/* an array of pointers now */
	NET_EPOCH_EXIT(et);
	return (mfct);			/* the table itself never moves */
}
```

### 3.1 Why these places

- **Drop the lock, then sleep.** The kernel already returns work to the
  caller in this situation (`del_m6if_locked()` now does what
  `ip6_mrouter_ifdetach()` needs). The alternative, a recursive or sleepable
  MIF6 lock, would hide the double removal instead of fixing it.
- **Recheck under the lock** instead of holding a lock across the whole
  `setsockopt()`: `sooptcopyin()` can fault and sleep, and the handlers
  already take MIF6 or MFC6, so the recheck costs one comparison.
- **Pointer array** instead of looking the table up under the lock
  everywhere: the forwarding path is lockless until it takes MFC6 and only
  holds the epoch, so a table that moves can still be written after the
  copy. With fixed tables, any pointer stays valid until the vnet goes away.

### 3.2 What userland sees

- A second register mif gets `EADDRINUSE`.
- A setsockopt that loses the race with its own `MRT6_DONE` gets `EPERM`.
- `MRT6_INIT` gets `EADDRINUSE` on a socket that already routes another FIB.
  After `SO_SETFIB`, the router socket gets `EPERM` for every `MRT6_*` call;
  only `close()` stops it. A daemon with one socket per FIB that never
  changes FIB after `MRT6_INIT` sees no change.

### 3.3 Not fixed

- `sysctl_mif6table` reads the mif table without the MIF6 lock (it can race
  with freeing the register interface).
- Loading the module while `net.fibs` grows in an existing vnet can race in
  `vnet_mroute_init()`.
- IPv6 module unload checks `V_ip6_mrouting_enabled` for the current vnet only.

## 4. Tested

| Configuration | Result |
|---|---|
| main 7fbab791c090, MRTEST kernel (`options MROUTING`) | Checksum, Pim, StoppedRouter and Mif tests fail as shown in section 2 |
| branch tip, MRTEST kernel | all IPv6 tests pass, no WITNESS warning |
| branch with the fault injection, before and after each race fix | table in section 2.5 |
| rebased tip 3f0ef4ea67b4, module kernel (`kldload ip6_mroute`) | all 10 IPv6 tests pass; fibgrow, fibmove and stale reproducers pass; dmesg clean |
| tip 5f236e46f644 (same kernel code, Register test added), module kernel | all 11 IPv6 tests pass, `Test1RRegisterINET6` gets `msgtype=1 mif=0 src=2001:db8:0:9::5 dst=ff05::1:2`; dmesg clean |
| main 968519d9fbcd, module kernel, `Test1RRegisterINET6` | panic in `if_simloop()` from `pim6_input()`, section 2.1 |
| Register received on a kernel without INVARIANTS | untested |
| IPv4 tests that need pimd | skipped (pimd not installed in the VM) |
| real hardware, other architectures | untested |
