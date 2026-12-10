# LinuxKPI 802.11: the per-device workqueue was never destroyed

Review: [#139](https://ron-dev.freebsd.org/FreeBSD/src/pulls/139).
Patch: [linuxkpi_80211_workq_leak.patch](linuxkpi_80211_workq_leak.patch)
(`LinuxKPI: 802.11: destroy the workqueue when the hw is freed`).

## 1. Background

A **workqueue** is Linux's way to run a function later in a kernel thread
(`include/linux/workqueue.h`). LinuxKPI implements each workqueue as a
FreeBSD `taskqueue(9)` with its own thread
(`sys/compat/linuxkpi/common/src/linux_work.c`: `linux_create_workqueue_common()`
starts it, `linux_destroy_workqueue()` drains and frees it).

mac80211, Linux's 802.11 stack, gives every Wi-Fi device a workqueue named
after the device; drivers queue work on it with `ieee80211_queue_work()`.
Linux creates it in `ieee80211_register_hw()` and destroys it in
`ieee80211_unregister_hw()` (`net/mac80211/main.c`), right after
`wiphy_unregister()`.

LinuxKPI's mac80211 layer (`linux_80211.c`) mirrors that:

| Linux | LinuxKPI |
|---|---|
| `ieee80211_register_hw()`: `alloc_ordered_workqueue()` | `linuxkpi_ieee80211_ifattach()`, line 7457 |
| `ieee80211_unregister_hw()`: `destroy_workqueue()` | **missing** |

## 2. The problem

Nothing destroyed `lhw->workq`. Each attach and detach of a LinuxKPI Wi-Fi
device left a taskqueue and its thread behind (code since 6b4cac814e32,
2021). With mt7925, every `kldload`/`kldunload if_mt7925` adds one kernel
thread named after the device:

```
$ procstat -at | grep -c ' mt79250 '     # module unloaded
7
$ sudo procstat -kk 0 | grep ' mt79250 ' | head -1
    0 100865 kernel  mt79250  mi_switch _sleep taskqueue_thread_loop fork_exit ...
```

Measured on the ZBook (idle, no traffic, devd stopped so it does not reload
the module): the thread count with the module unloaded was 891, 892, 893
after successive cycles.

## 3. The fix

```diff
 	lhw = HW_TO_LHW(hw);
+
+	/*
+	 * Not in ifdetach: drivers may still cancel delayed work queued here
+	 * after ieee80211_unregister_hw(), and that reads the workqueue.
+	 */
+	if (lhw->workq != NULL)
+		destroy_workqueue(lhw->workq);
+
 	free(lhw->ic, M_LKPI80211);
```

The destroy goes in `linuxkpi_ieee80211_iffree()` (line 7291), which
`ieee80211_free_hw()` calls, not in `linuxkpi_ieee80211_ifdetach()`, the
counterpart of the allocation that mac80211's placement suggests:

- A **delayed work** is a timer (a `callout(9)`) that queues the work when it
  fires. To cancel one whose timer is still armed, LinuxKPI stops the timer
  and then also reads `dwork->work.work_queue->taskqueue`
  (`linux_cancel_delayed_work_sync_int()`, `linux_work.c`). Linux stops the
  timer and never looks at the workqueue.
- Drivers cancel after `ieee80211_unregister_hw()`: rtw89 arms
  `ser_alarm_work` on this workqueue during an error recovery and cancels it
  in `rtw89_ser_deinit()`, after `rtw89_core_unregister()`. Destroying the
  workqueue at unregister made that cancel read freed memory.
- `ieee80211_free_hw()` is the driver's last call into mac80211: every cancel
  is done by then.

`lhw->workq` is NULL at that point when `ifattach()` never ran: mt7925 calls
`ieee80211_free_hw()` after a failed hardware init without having
registered (the wiphy is allocated with `kzalloc()`). The NULL check also
covers the error path of `ifattach()`, which returns without destroying it.

`linux_destroy_workqueue()` drains the work already queued before freeing.
It does not wait for a delayed-work timer that is still armed: a driver that
never cancels its delayed work (on Linux too) keeps a timer pointing into
memory that `ieee80211_free_hw()` frees anyway.

## 4. Tested

ZBook Ultra G1a, 2026-12-10, mt7925, kernel built from main ab60823017a7
with the MT7925 series:

| Kernel | Threads after each idle unload | `mt79250` threads left | Failed init (no firmware), 4 attaches | Wi-Fi (iperf3 TX / RX) |
|---|---|---|---|---|
| without the fix | 891, 892, 893 | one more per cycle | ENXIO, no leak | 492 / 330 Mbit/s |
| with the fix | 891, 891, 891 (cycle 4: 887, other threads exited) | 0 | ENXIO, no panic (`free_hw` with `workq` NULL) | 513 / 331 Mbit/s |

Not tested: other LinuxKPI Wi-Fi drivers (iwlwifi, rtw88, rtw89).
