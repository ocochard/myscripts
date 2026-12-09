# if_purgeaddrs(): use-after-free when an address add fails during destroy

Patch: `if_purgeaddrs_uaf.patch` (sys/net/if.c), Drew Gallatin's fix
630b60a2184a from ocafirmware branch NCD-10560-fix_race_in_if_purgeaddrs.
Bugzilla PR 301108.
Test-only fault injection: `if_purgeaddrs_uaf_inject.diff` (never commit).
Guest test script: `if_purgeaddrs_uaf_run.sh` (run with ../kern-test-vm).

## Background

- **ifaddr**: one address on an interface (`struct ifaddr`,
  sys/net/if_var.h). IPv4 extends it as `struct in_ifaddr`
  (sys/netinet/in_var.h). Every interface keeps its addresses on the
  list `ifp->if_addrhead`.
- **Reference count**: an ifaddr lives while `ifa_refcnt > 0`. Being on
  `if_addrhead` holds one reference. `ifa_ref()`, `ifa_try_ref()` and
  `ifa_free()` are in sys/net/if.c:1682-1716. The last `ifa_free()`
  frees the memory after the current net epoch ends.
- **Net epoch**: readers walk the list inside `NET_EPOCH_ENTER/EXIT`
  without a lock. The epoch only guarantees that memory seen inside the
  section stays valid until `NET_EPOCH_EXIT`. After the exit, a pointer
  without a reference can point to freed memory.
- **in_control_sx**: one sx lock that serializes all IPv4 address adds
  and deletes (`in_control_ioctl()`, sys/netinet/in.c).
- **if_purgeaddrs()** (sys/net/if.c:949): called by `if_detach()` when an
  interface is destroyed. It deletes all addresses one by one.

## The problem

`if_purgeaddrs()` picks the first non-link address inside the epoch,
leaves the epoch with no reference, and calls `in_control(SIOCDIFADDR)`.
If that call does not return 0, the code falls through to an
unconditional `CK_STAILQ_REMOVE()` of the ifa it picked.

`in_aifaddr_ioctl()` (sys/netinet/in.c) links a new address on
`if_addrhead` early, then calls the driver and adds routes. If a later
step fails, label `fail1` unlinks the address and frees it.

```mermaid
sequenceDiagram
    participant A as ifconfig lagg0 192.0.2.2/24
    participant D as ifconfig lagg0 destroy
    A->>A: xlock in_control_sx, link ifa on if_addrhead
    D->>D: if_purgeaddrs: find ifa in epoch, exit epoch (no ref)
    D->>D: in_control(SIOCDIFADDR): wait for in_control_sx
    A->>A: later step fails: fail1 unlinks and frees ifa, unlock
    D->>D: no such address: EADDRNOTAVAIL
    D->>D: CK_STAILQ_REMOVE(stale ifa): walks off the list end
```

`CK_STAILQ_REMOVE()` of an element that is not on the list walks to the
end, gets a NULL element and reads its `ifa_link` field at offset 0x28.

Measured:

- Jenkins: `sys/net/if_lagg_test:up_destroy_stress` panics about 1 run
  in 50 (60 s per run). Core: `fault virtual address = 0x28`, freed ifa
  (0xdeadc0de) not on `if_addrhead`.
- bhyve guest, unpatched debug kernel, natural stress for 180 s: no
  panic (8999 up / 11327 destroy cycles).
- bhyve guest, unpatched kernel plus the fault injection (SIOCAIFADDR
  sleeps 300 ms with `in_control_sx` held after linking, then takes
  `fail1`): panic on the first round:

```
Fatal trap 12: page fault while in kernel mode
fault virtual address	= 0x28
#4 0xffffffff80db1520 at if_detach_internal+0x1f0
#6 0xffffffff80dc07a2 at lagg_clone_destroy+0x112
```

  The instruction pointer maps to sys/net/if.c:995, the
  `CK_STAILQ_REMOVE()` in `if_purgeaddrs()`.

The test disables IPv6 on the lagg (`inet6 ifdisabled`), and the INET6
branch always `continue`s, so the stale ifa is an IPv4 one.

## Is it a recent regression?

No code change. `git blame` shows the fall-through remove dates from
2005 (45778b37b2e5) and the INET branch from 2019-2022. Upstream, no
commit since 2026-09-15 touches `if_purgeaddrs()`, `in_aifaddr_ioctl()`
or `lagg_clone_destroy()`; the only sys/netinet/in.c change is
4bb60157646d (OSIOCAIFADDR deprecation warning). The faulting kernel
is a downstream build
(merge 21550d239b03, not in this tree); the change that made the test
fail more often changed the timing, and is still to be found in that
merge's range. Not checked: which step of `in_aifaddr_ioctl()` fails on
a dying lagg in the real run.

## The fix

Root cause: 88d57e9eacb5 (2018, D17647) stopped holding the epoch across
`in_control()` to avoid a deadlock, but kept using `ifa` after
`NET_EPOCH_EXIT` with no reference. The fix takes that reference, and
stops treating a failed IPv4 delete as "remove it by hand".

```diff
 		CK_STAILQ_FOREACH(ifa, &ifp->if_addrhead, ifa_link) {
 			if (ifa->ifa_addr->sa_family != AF_LINK)
 				break;
 		}
+		if (ifa != NULL && !ifa_try_ref(ifa)) {
+			NET_EPOCH_EXIT(et);
+			continue;
+		}
 		NET_EPOCH_EXIT(et);
...
-			if (in_control(NULL, SIOCDIFADDR, (caddr_t)&ifr, ifp,
-			    NULL) == 0)
-				continue;
+			/* The address may already have been removed. */
+			in_control(NULL, SIOCDIFADDR, &ifr, ifp, NULL);
+			ifa_free(ifa); 	/* drop ref */
+			continue;
```

Every other path also drops the reference taken in the epoch.

- `ifa_try_ref()`, not `ifa_ref()`: inside the epoch the walk can still
  see an ifa whose last reference was just dropped; `ifa_ref()` asserts
  on 0, `ifa_try_ref()` fails and the loop rescans from the head. A
  linked ifa always holds the list reference, so the rescan terminates.
  Same pattern as `reference_nhop_deps()` (sys/net/route/nhop_ctl.c).
- The reference also covers the read of `*ifa->ifa_addr` after the epoch
  exit, a second, smaller window of the same bug.
- Why ignoring the `in_control()` error is correct: with `cred == NULL`,
  `in_difaddr_ioctl()` returns only 0 or EADDRNOTAVAIL, and EADDRNOTAVAIL
  only when no AF_INET address with this IP is on the interface. A
  failure therefore proves this ifa is already unlinked, and the loop
  rescans. The old fallback was wrong for IPv4 even without the race: it
  unlinked the ifa from `if_addrhead` only, leaving it on
  `V_in_ifaddrhead` and in the address hash.

Alternatives:

- Keep the fallback and search `if_addrhead` under `IF_ADDR_WLOCK` before
  removing (an earlier draft). It works (same A/B result) but keeps a
  fallback that is never correct for IPv4.
- Skip an ifa whose `ifa_try_ref()` fails in the same walk instead of
  rescanning (another draft, same A/B result). No measurable difference;
  the rescan reads more simply.
- Refuse SIOCAIFADDR on an `IFF_DYING` interface. A check-then-act race
  remains (the flag can be set after the check), so if_purgeaddrs()
  still needs the reference.
- Hold `in_control_sx` across the scan. The lock is private to
  sys/netinet/in.c and IPv4-only; exporting it to sys/net is a layering
  change for no extra safety.

Not fixed: the INET6 branch has the same shape. `in6_purgeifaddr()` of an
address that a concurrent SIOCDIFADDR_IN6 already removed unlinks it a
second time in `in6_unlink_ifa()` (sys/netinet6/in6.c). The patch keeps
that memory valid (reference held) but does not stop the double unlink.
The fallback remove for families other than INET and INET6 is unchanged.

## Tested

bhyve guest, 4 vCPU, GENERIC (INVARIANTS, WITNESS) + `device lagg`,
main 4482e5ea08a2.

| Kernel | Test | Result |
|---|---|---|
| unpatched | natural stress 180 s | no panic, 8999 up / 11327 destroy |
| unpatched + injection | forced race, 20 rounds | panic round 1, if.c:995, VA 0x28 |
| patched + injection | forced race, 20 rounds | 20/20, `ifaddr` InUse 19 before, 19 after |
| patched + injection off | natural stress 180 s | no panic, 9020 up / 11328 destroy |

Untested: INET6 addresses on the destroyed interface; non-amd64; the
full kyua `if_lagg_test` suite; the downstream kernel from the core.
