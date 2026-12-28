# Multicast routing reproducers

Reproducers for [ip6_mroute_pim6_fixes.md](../ip6_mroute_pim6_fixes.md) and
[ip_mroute_fib_fixes.md](../ip_mroute_fib_fixes.md). Run them as root in a
test VM with `net.fibs` set to 2 or more. Each prints its results, then
`REPRO-END ...` if the kernel survived. The races need a test-only delay in
the kernel; never put those in a commit.

| Script | Bug | Kernel change needed |
|---|---|---|
| repro_v4fib.py | stopping FIB 1's router disables FIB 0 | none |
| repro_v4tq.py | bandwidth upcalls late after a router stops | none |
| repro_v4unload.py `jail` / `unload` | callouts outlive the last router | `ip_mroute` as a module; `pause("mrinj", hz / 2)` after the table free in `vnet_mroute_uninit()` and after the lock destroy in `MOD_UNLOAD` |
| repro_v4leq.py | LEQ meter drained with the lock held | hold the lock 3.5 s in `free_bw_list()` and `callout_reset_on(..., 1)` the meter callout, so the CPU 0 softclock does not hide it |
| repro_v4null.py | handler uses the hash table `MRT_DONE` freed | `pause("mrinj", hz)` after the router check in `X_ip_mrouter_set()` for `MRT_ADD_MFC`, `MRT_DEL_MFC`, `MRT_API_CONFIG` |
| repro_v4stale.py | stale handler changes the next router | same, for `MRT_ADD_MFC`, `MRT_API_CONFIG`, `MRT_ASSERT`, `MRT_ADD_VIF` |
| repro_v4vif.py | `add_vif()` frees an interface it does not own | none |
| repro_v4fibmove.py, repro_v6fibmove.py | router socket moved with `SO_SETFIB` | none |
| repro_v4initfail.py | `MRT_INIT` failure leaves the table set up | fail the first `buf_ring_alloc()` in `ip_mrouter_init()` |
| repro_v4fibgrow.py | table freed while `net.fibs` grows | [inject_v4_add_vif_delay.diff](inject_v4_add_vif_delay.diff) |
| repro_v6stale.py, repro_v6fibgrow.py | same two races for IPv6 | [inject_v6_setsockopt_delay.diff](inject_v6_setsockopt_delay.diff) |

`mrlib.py` and `mrlib6.py` hold the socket helpers; run the scripts from this
directory.
