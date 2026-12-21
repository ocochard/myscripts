# MT7925 Wi-Fi on FreeBSD (HP ZBook Ultra G1a)

Status, analysis, patch series and test log for the MediaTek MT7925 (Filogic 360, PCI `14c3:7925`)
on FreeBSD 16.0-CURRENT.
Hardware context: [HP.ZBook.Ultra.G1a.md](../HP.ZBook.Ultra.G1a.md).
Patches: one per commit in [mt7925/](mt7925/), listed in
[Commits to land, in order](#commits-to-land-in-order); the whole series as
one diff: [mt7925_wifi_series.patch](mt7925_wifi_series.patch).

**Sent for review in two parts.** The 7 LinuxKPI and lindebugfs commits
(1, 2, 5 to 9) form branch `pr/lkpi-mt7925`
([#125](https://ron-dev.freebsd.org/FreeBSD/src/pulls/125)); the 5 mt76
commits (3, 4, 10 to 12) sit on top of it as `pr/mt7925`
([#138](https://ron-dev.freebsd.org/FreeBSD/src/pulls/138)). Both are on
FreeBSD main bfd112291398 (2026-12-10). The LinuxKPI part:
[mt7925/lkpi-mt7925-review.patch](mt7925/lkpi-mt7925-review.patch).

| # | Commit | Subject |
|---|---|---|
| 1 | cada4c7d004f | LinuxKPI: idr: allow lookups after idr_destroy() |
| 2 | 993e2f9e727d | lindebugfs: export debugfs_create_devm_seqfile() |
| 5 | b6f8c7b12407 | LinuxKPI: skbuff: make napi_consume_skb() free the skb |
| 6 | 485d4f613892 | LinuxKPI: page pool: work without PAGE_IS_LKPI_PAGE |
| 7 | a4114b4adc71 | LinuxKPI: skbuff: cache skb data allocations below mem_limit |
| 8 | 25cfc64f8e6a | LinuxKPI: 802.11: set an airtime estimate on dequeued frames |
| 9 | 61b902cdfa51 | LinuxKPI: 802.11: request TX status only when needed |
| 3 | 6c6579a0f9ef | mt76: mt7925: depend on lindebugfs when debugfs is built |
| 4 | 5d2c7b9bea75 | mt76: mt7925: do not hang kldload when hardware init fails |
| 10 | 2d2ed0863d3b | mt76: mt7921: do not hang kldload when hardware init fails |
| 11 | 356c09e8aec1 | mt76: remove the debugfs directory when the device goes away |
| 12 | fff49d65e269 | mt76: mt7925: enable suspend and resume |

The per-commit patches in [mt7925/](mt7925/) keep the numbers in the
first column. Test of this series (2026-12-10, `kernel.mt7925r`: main
ab60823017a7, the 12 commits and #115's acpi_cpu s2idle commit for key
wake; the pushed commits differ only by their `Pull Request:` trailers and
main's 9 newer commits, of which only 279add6eaef3 touches LinuxKPI, for
powerpc64):

| Test | Result |
|---|---|
| Boot with firmware | `mt79250` and `lkpi80211_pm0` attach |
| Boot with `/boot/firmware/mediatek/mt7925` moved aside | `hardware init failed`, `attach returned 6`, boot goes on, device stays unattached |
| 3 more failed attaches (`devctl attach`) | LinuxKPI malloc types, UMA zones and kernel threads unchanged |
| `zzz` with the failed device | suspends and resumes (16 min asleep) |
| Firmware back, `devctl attach`, WPA2 | associates, 5600 MHz VHT80 |
| iperf3 TX / RX over `wlan0` to a wired host, 10 s | 492 / 330 Mbit/s, 0 retransmits; `skbuff` zone 0 in use afterwards |
| `zzz` with Wi-Fi associated, key wake | `wlan0` comes back without reload; TX / RX 414 / 328 Mbit/s |

firmware(9) keeps raw-file images cached after the first load, so the
missing-firmware test needs a boot with the files moved aside.
Not tested: mt7921 (no hardware).

The `skb_linearize()` fix was not exercised at runtime: with dtrace on
the running kernel, 10 scans and 300 pings made no call to
`lkpi___skb_linearize()`, and the LinuxKPI kmalloc count stayed at 4177
over 15 scans, so only MCU events larger than one RX buffer reach it.
All 7 commits build one by one (`buildkernel GENERIC-NODEBUG`).

## Status (2026-11-12)

| Step | Stock tree | With the patch + `compat.linuxkpi.skb.mem_limit=1` |
|---|---|---|
| PCI attach, firmware files read | yes | yes |
| MCU replies (patch semaphore, HW/SW version) | no, every message times out | yes |
| ROM patch download | no | yes |
| WM (RAM code) firmware start | no | yes, `WM Firmware Version: ____000000, Build Time: 20260106153120` |
| Registers with net80211 (`net.wlan.devices: mt79250`) | no | yes |
| `ifconfig wlan0 create`, scan | no | yes, 2.4 GHz and 5 GHz APs seen |
| WPA2 association, DHCP | no | yes, 2.4 GHz 11ng HT20 and 5 GHz 11ac VHT80 |
| Throughput (iperf3, TCP, 10 s) | no | TX 474 to 509, RX 289 to 314 Mbit/s (5 GHz ch 100, Linux 577/426), see [Throughput](#throughput) |
| Disconnect, reconnect, BSS switch, `kldunload` | no | yes (needs the idr fix below) |
| Failure handling | `kldload` hangs forever, reboot needed | attach fails with ENXIO, `kldunload` works |

The scan reports rates up to 54M; that is net80211's scan list column, not a measured link rate.
Throughput is far below the PHY rate (130M on 2.4 GHz, 360M on 5 GHz), see
[Throughput](#throughput).

## Why the stock driver does not work

FreeBSD has the mt76 sources (`sys/contrib/dev/mediatek/mt76`) and module
Makefiles (`sys/modules/mt76/core`, `sys/modules/mt76/mt7925`), but
`sys/modules/Makefile` does not list `mt76`, so nothing is built.
Building the modules by hand and loading them shows separate problems,
each hiding the next one (a fourth one shows up once traffic flows).

### 1. No page pool: the driver gets no receive buffers

Linux network drivers get their receive (RX) buffers from a *page pool*:
a per-queue allocator that hands out whole pages, already mapped for DMA,
and takes them back when the network stack is done with the packet.
mt76 uses it for every RX ring, including the ring that carries replies from
the chip's microcontroller (MCU).

LinuxKPI (FreeBSD's Linux compatibility layer for drivers) has a page pool
since July 2026 (bz@, e4795d3dbee7 and e591a7662143), but all of it sits under
`#ifdef PAGE_IS_LKPI_PAGE`.
That macro is never defined: it waits for a rework where LinuxKPI gets its own
`struct page` instead of aliasing FreeBSD's `vm_page`.
Without it `linuxkpi_page_pool_alloc_frag()` returns NULL, the driver prints
`!!! LinuxKPI page pool not supported yet!!!`, the RX rings stay empty, and
every MCU command times out:

```
mt79250: Message 00000010 (seq 1) timeout
mt79250: Failed to get patch semaphore
mt79250: hardware init failed
```

Why the page itself cannot hold the data: the LKPI branch stores the pool
pointer and the DMA address *inside* `struct page` (`p->pp`, `p->dma_addr`).
A `vm_page` has no such fields.

The patch keeps that information in a side table instead: a hash table keyed
by the page pointer, with one small record per page handed out
(device, DMA address, direction, mapped or not), protected by one mutex.

| Operation | What the side table does |
|---|---|
| `page_pool_alloc_frag()` | `alloc_page()`, DMA-map it if the pool asked for it (`PP_FLAG_DMA_MAP`), sync for the device (`PP_FLAG_DMA_SYNC_DEV`), insert the record |
| `page_pool_get_dma_addr()` | look the page up, return the stored DMA address |
| `page_pool_put_full_page()` | remove the record, unmap, free the record, free the page |

Two details matter:

- mt76 finds the pool of a page with `pp_page_to_nmdesc(page)->pp`, a cast
  that only makes sense on Linux. On FreeBSD that pointer is garbage, so
  `put_full_page` ignores its `pp` argument and uses the table.
- The skb free path must give pool pages back to the pool, or the record and
  its DMA mapping leak. mt76 builds RX skbs two ways: page fragments
  (`skb_add_rx_frag`) and a head built directly on a pool page
  (`napi_build_skb`). Both now go through `page_pool_put_full_page()` when the
  skb is marked for recycling (`skb_mark_for_recycle`).

Side note: the existing LKPI branch never unmaps the DMA mapping when a page
is returned; the side-table branch does.

### 2. Init failure hangs `kldload` forever

FreeBSD added a `wait_for_completion(&dev->mt76.drv_start_complete)` to
`mt7925_register_device()` so that `kldload` returns only after the init work
finished.
The matching `complete()` is only reached on success (`mac80211.c`, after
`MT76_STATE_REGISTERED` is set).
When init fails, the work returns early, nobody calls `complete()`, and
`kldload` sleeps forever in state D while holding the linker lock: every later
`kldload` or `kldunload` blocks too, and only a reboot recovers.

The patch adds `mt7925_init_done()`, called on each early-return path of the
init work, and makes `mt7925_register_device()` return `-ENXIO` when the
device did not reach `MT76_STATE_REGISTERED`.
Before the init work ran, probe had already set up DMA (`mt7925_dma_init()`:
rings, page pools, NAPI, and the WFDMA engine running). Probe's error label
only frees the IRQ and the device, so a FreeBSD block in `mt7925_pci_probe()`
first calls `mt7925e_unregister_device()`, the teardown remove uses.
Without it, every failed attach (for example, with no firmware package)
leaked two NAPI taskqueue threads and the rings, and left the DMA engine
running.
Linux instead returns 0 and leaves the device attached; remove tears it
down later. On FreeBSD that is worse once commit 12 builds the PCI suspend
handler: for a device whose init failed, `mt7925_pci_suspend()` waits 3 s
for a firmware event that never comes and returns `-ETIMEDOUT`, so every
system suspend would be aborted.
mt7921 has the same wait and bug, fixed the same way by commit 10; mt7915
and mt7996 register before their wait, so they cannot hang.

### 3. Firmware chunks fail to DMA-map above 4 GB

With the page pool in place, the MCU answers, but the ROM patch download fails:

```
mt79250: Failed to send patch: -12
```

Instrumenting `mt76_dma_tx_queue_skb_raw()` showed `dma_map_single()` failing on
every 4096-byte firmware chunk, each starting at page offset 0x40, and
`compat.linuxkpi.lkpi_pci_nseg1_fail` counted 20 failures (10 retries, 2 per
retry).

The chain:

1. mt7925 declares a 32-bit DMA mask.
2. The skb data comes from `__kmalloc()`, which can return memory above 4 GB.
   RX buffers do not have this problem: they come from the page pool with
   `GFP_DMA32` (`mt76_get_page_pool_buf()`). Firmware chunks and other MCU
   messages come from plain `alloc_skb()` (`mt76_mcu_msg_alloc()`).
3. The bus_dma layer must then copy the buffer through bounce pages below 4 GB.
4. A 4096-byte buffer at offset 0x40 spans two pages, so it bounces into two
   separate pages: two DMA segments.
5. LinuxKPI's `dma_map_single()` only accepts one segment and fails.

LinuxKPI already has a knob for this case: the loader tunable
`compat.linuxkpi.skb.mem_limit=1` makes skb data come from `contigmalloc()`
below 4 GB (physically contiguous, no bounce).
With it, `lkpi_pci_nseg1_fail` stays at 0 and the firmware loads.

A related latent bug: `dma_map_single()` maps `vtophys()` of the buffer start
for the whole length, which is only correct if the buffer is physically
contiguous. `__kmalloc()` of more than a page does not guarantee that.

### 4. Station teardown panics in idr_remove()

Forcing a switch from one BSS to another (`wpa_cli bssid` + `reassociate`)
made LinuxKPI refuse the transition
(`lkpi_iv_newstate: error 95 during state transition 2 (AUTH) -> 2 (AUTH)`)
and tear the station down, which panicked:

```
__mtx_lock_sleep
idr_remove (id=-1)          linux_idr.c:276
mt76_tx_status_skb_get
mt76_wcid_cleanup
__mt76_sta_remove
mt76_sta_state
lkpi_80211_mo_sta_state
lkpi_sta_auth_to_scan
```

mt76 cleans the same station entry (`wcid`) twice, which is fine on Linux:
there an idr has no lock and `idr_destroy()` only frees the tree, leaving an
empty idr that can still be searched.
LinuxKPI's `idr_destroy()` also destroys the idr's mutex, so the second
cleanup locks a destroyed mutex and faults.
LinuxKPI already guards a second `idr_destroy()` with
`IDR_LOCK_INITALIZED()`; the patch adds the same guard to `idr_remove()`,
`idr_find()` and `idr_get_next()`, which then return NULL like on an empty
idr. With it, the same BSS switch logs error 95 and reconnects, no panic.
`idr_for_each()` needs nothing: it does not lock and a destroyed idr has no
tree.

## Throughput

iperf3 to a wired host, 10 s, TCP unless noted, Mbit/s:

| Link | `hw_crypto=0` TX / RX | `hw_crypto=1` TX / RX |
|---|---|---|
| 2.4 GHz ch 11, HT20, PHY 130M, -49 dBm | 27.8 / 26.2 | 23.1 / 35.3 |
| 5 GHz ch 36, VHT80, PHY 360M, about -73 dBm | 22.4 / 35.4 | 26.0 / 51.7 |
| 2.4 GHz, UDP TX at 300M offered | | 66.7 delivered |

- With `compat.linuxkpi.80211.hw_crypto=0` (the default) CCMP runs in
  software and `linux_80211.c` disables RX A-MPDU
  (`ifconfig -v wlan0` shows `-ampdurx`), because modern firmware cannot
  aggregate frames it cannot decrypt.
  The loader tunable `compat.linuxkpi.80211.hw_crypto=1` turns `ampdu` on in
  both directions and lifts RX by 35 to 45%.
- TX stays at 23 to 26 Mbit/s with TCP whatever the link, but UDP pushes 67
  Mbit/s on the 2.4 GHz HT20 link: the radio path is not the limit, the TCP
  TX path is. Not found yet.
- `lkpi_ic_addba_request: mo_ampdu_action returned AMPDU_TX_START_IMMEDIATE`
  is informational: LinuxKPI logs it and continues with net80211's ADDBA
  request.
- The 5 GHz AP FreeBSD used is the middle-distance unit of the mesh (about
  -73 dBm). The unit in the same room has its 5 GHz radio on channel 100,
  which FreeBSD never listed in a scan; FreeBSD defaulted to
  `regdomain FCC country US` while Linux runs `country FR: DFS-ETSI`.

### Linux comparison (same laptop, Ubuntu, Linux 7.0.0-43, `mt7925e`)

Same mesh of three AP units: one in the same room (`6b:85` 2.4 GHz,
`6b:86` 5 GHz), one at middle distance (`6b:a3`, `6b:a4`), one far
(`6b:a6`, `6b:a7`). Linux pinned to each BSSID with
`nmcli con modify cocacola 802-11-wireless.bssid`.

| AP | Linux link | Linux TCP TX / RX | Linux UDP TX | FreeBSD link | FreeBSD TCP TX / RX | FreeBSD UDP TX |
|---|---|---|---|---|---|---|
| `6b:85` 2.4 GHz, near, -48 dBm | HE, 287M | 152 / 139 | 143 | HT20, 130M | 23 / 35 | 67 |
| `6b:a4` 5 GHz ch 36, far, -67 dBm | HE80, 324M | 199 / 195 | 174 | VHT80, 360M | 26 / 52 | not run |
| `6b:86` 5 GHz ch 100, near, -49 dBm | HE80, 961M | 577 / 426 | not run | VHT80, 360M (`country FR`) | 41.5 / 74.9 | not measured |

- net80211 has no 802.11ax (HE), so FreeBSD links at HT/VHT rates.
- UDP TX efficiency is similar on both (about half the PHY rate), so the
  radio path works; TCP TX at a third of UDP is FreeBSD-specific (Linux TCP
  matches its UDP).
- Channel 100 shows up on FreeBSD after `ifconfig wlan0 country FR`
  (default was `regdomain FCC country US`, which hid it).

### Where the TCP TX time goes (2.4 GHz near AP, `hw_crypto=1`)

| Check | Result | Meaning |
|---|---|---|
| mt76 debugfs `tx_stats`, before and after a 10 s TCP TX run | `BA miss count: 0`, A-MPDU length histogram +45000 in a large bin | firmware builds aggregates and gets block acks; no sign of a sequence number / BA window mismatch |
| iperf3 sender `Retr` | 0 | TCP sees no loss |
| iperf3 `-P 4` | 34 Mbit/s total, same as 1 stream | not a per-connection window limit |
| ping during the run | 390 ms average (5 ms idle) | a deep queue fills: the link drains TCP at about 33 Mbit/s while it drained UDP at 67 |

UDP offered at 60 Mbit/s on the 5 GHz channel 100 link also stalls at
42 to 47 Mbit/s without loss, so the limit is not TCP-specific.

### TX path trace: the hardware starves (5 GHz channel 100, `hw_crypto=1`)

DTrace over a 10 s TCP run, then a 10 s UDP run:

| Function (thread) | TCP | UDP |
|---|---|---|
| `lkpi_80211_txq_task` (`thread taskq`) | 508 runs, 126 ms total, max 1.8 ms | 51345 runs (1 frame each), 194 ms |
| `lkpi_80211_txq_tx_one` | 38710 frames, 81 ms total | 51387 frames, 114 ms |
| `mt76_txq_schedule` (`mt76-tx` worker) | 251916 calls | 315980 calls |
| `mt76_dma_rx_poll` (`ndev napi taskq`) | 66681 | 69316 (TX completions come back through the RX ring) |

The CPU is idle and LinuxKPI hands frames to mt76 quickly. But sampling
`mt76/xmit-queues` during the TCP run shows the data DMA ring (`WFDMA0`)
holding only 0 to 3 frames, and `mt76/acq` shows the firmware AC queues
empty, while the ping RTT shows a 390 ms backlog upstream.

The cause is in how mt76 meters frames without an airtime estimate:
`mt76_txq_send_burst()` stops when `wcid->non_aql_packets >=
MT_MAX_NON_AQL_PKT` (16), and a frame counts as non-AQL when
`info->tx_time_est == 0` (`tx.c:309`). On Linux, mac80211's Airtime Queue
Limits fill `tx_time_est` for every frame, so this cap only applies to
special frames. LinuxKPI never sets `tx_time_est`, so on FreeBSD every frame
counts and a station never has more than 16 frames in flight.

Test with `MT_MAX_NON_AQL_PKT` raised to 256 (test only):

| Cap | TCP TX | TCP RX |
|---|---|---|
| 16 (stock) | 41.5 | 74.9 |
| 256 | 69.4 | 77.9 |

TX gains 67%, still far from Linux (577): there is a further limit.

### Second TX limit: `skb.mem_limit=1` makes every skb a `contigmalloc()`

With the cap at 4096 (effectively off), one TCP TX run right after a module
reload reached 230 Mbit/s, then later runs fell back to 35 to 42 Mbit/s and
the kernel logged `lkpi_80211_txq_tx_one: skb alloc failed 0 + 162`.
DTrace on `contigmalloc()` during an 8 s TCP TX run at 41.8 Mbit/s:

| | |
|---|---|
| calls | 29352 (one per skb) |
| calls taking 2 to 4 ms | 2844 |
| total time | 7.4 s of the 8 s run |
| failures | 3 |

`compat.linuxkpi.skb.mem_limit=1` (the workaround for blocker 3) allocates
every skb data buffer with `contigmalloc()` below 4 GB, rounded up to a power
of two. Once low memory fragments, each allocation scans for free pages and
takes milliseconds, on the single `taskqueue_thread` that carries all TX
frames (and all RX frames into net80211). That explains the 230 Mbit/s on
fresh memory and the decay afterwards.

Fix direction: drop the global tunable; keep data buffers below 4 GB only
for devices whose DMA mask needs it, from a cached allocator (a UMA zone of
DMA32 pages for skbs up to a page, `contigmalloc()` only for the rare larger
ones such as firmware chunks), or make the DMA mapping of a page-crossing
buffer work without `contigmalloc()`.

### The allocator fix

`linuxkpi_alloc_skb()` with `compat.linuxkpi.skb.mem_limit` set now takes
the skb data buffer from one of five UMA zones (256, 512, 1024, 2048 and
4096 bytes on amd64) instead of calling `contigmalloc()` every time:

- UMA keeps freed buffers in per-CPU caches, so a typical TX skb (about
  1.6 KB, the 2048 zone) is reused without touching the page allocator.
- Each zone gets its slabs from `kmem_alloc_contig_domainset()` limited to
  the same physical range as before (below 4 GB for `mem_limit=1`), so the
  device's 32-bit DMA mask still holds without bouncing.
- Each zone is created with an alignment equal to its item size, the trick
  busdma's own `busdma_bufalloc` uses on arm/arm64 (not built on amd64), so
  an item never crosses a page boundary and maps as one DMA segment.
- Larger buffers (firmware chunks of 4096 bytes plus a header) still use
  `contigmalloc()`; there are a few per firmware load.
- The free side finds the zone again from `skb->end - skb->head`, the size
  the buffer was allocated with (both are only set at allocation, and copied
  together in `__skb_linearize`).

Measured (5 GHz channel 100, `hw_crypto=1`, 10 s TCP runs):

| mt76 non-AQL cap | TCP TX | TCP RX | `contigmalloc()` calls in an 8 s TX run |
|---|---|---|---|
| 16 (stock) | 36.2 | 66.8 | 0 (zones served 56k + 30k requests, no failure) |
| 4096 (test) | 227, 160, 237 (three runs) | 78.2 | not measured |

Throughput no longer decays with time. With the stock cap TX is now held
by the 16-frame non-AQL limit alone.

### TX skb leak: `napi_consume_skb()` is a stub

With the cap at 4096 the `skbuff` and `lkpiskb 2048` zones showed 490000
items in use after a few runs, about 1 GB, and the count did not drop when
idle. mt7925 completes TX frames from its TX-free event: mt76 passes a
`free_list` in the TX status, LinuxKPI appends the skb to it, and
`mt7925_mac_tx_free()` frees the list with `napi_consume_skb(skb, 1)`.
LinuxKPI's `napi_consume_skb()` (also on current main) is
`SKB_TRACE(); SKB_TODO();`: it frees nothing. The patch makes it call
`consume_skb()` (after a NULL check), which is what it does on Linux minus
the NAPI skb cache. After the fix, 556000 more allocations left the in-use
counts unchanged; TCP TX 165, 276, 195 Mbit/s.

### Airtime estimate for dequeued frames

`linuxkpi_ieee80211_tx_dequeue()` now sets `info->tx_time_est` on every
frame it hands to the driver, as mac80211 does in `ieee80211_tx_dequeue()`:
frame length divided by the node's net80211 TX rate
(`ieee80211_node_get_txrate_kbit()`, 6 Mbit/s if unknown), stored in the
10-bit field in 4 µs units. mt76 only tests the field for non-zero, so this
alone lifts the 16-frame non-AQL cap.

Two limits of this version:

- The rate is net80211's view of the link; LinuxKPI does not update
  `ni_txrate` from the firmware's rate control, so the estimate is rough.
- LinuxKPI has no Airtime Queue Limits. On Linux, mac80211 stops dequeuing
  once a station has about 5 to 12 ms of estimated airtime in flight. Here,
  frames flow until mt76 stops the queue because the DMA ring is nearly
  full, so the queue (and latency) moves into the hardware ring: ping under
  load was 30 to 60 ms with the cap raised, against 4 ms idle. Real AQL in
  LinuxKPI (pending airtime per station and AC, decremented on TX status,
  dequeue refused above the limit) is the follow-up.

Measured with the stock mt76 (cap 16, no driver edit), 5 GHz channel 100:

| Run | TCP TX | ping under load avg / max |
|---|---|---|
| 1 | 244 Mbit/s | 75 / 152 ms |
| 2 | 254 Mbit/s | 59 / 105 ms |
| 3 | 232 Mbit/s | 40 / 77 ms |
| TCP RX | 78.8 Mbit/s | 24 / 42 ms |

Same modules without the estimate: 36 Mbit/s TX. Skb zones back to 0 in use
after 636747 allocations: no leak.

### RX: TCP capped, UDP is not

| Test (5 GHz ch 100, cap 4096) | Result |
|---|---|
| TCP RX, 1 stream / 4 streams | 79 / 84 Mbit/s total, sender `Retr 0` |
| UDP RX at 400 Mbit/s offered | 274 Mbit/s received (28% loss) |
| ping during TCP RX | 22 ms average (4 ms idle) |
| `mt76_dma_rx_poll` | 0 or 1 frames per poll, 110k polls for 70k frames |
| `ieee80211_input_mimo` | runs on `thread taskq`, the same thread as TX |

The radio and RX path carry 274 Mbit/s; TCP RX is held by its ACK stream,
which goes out through the same TX path and the same `taskqueue_thread`
that spends its time in `contigmalloc()`.
The proper fix belongs in LinuxKPI: an airtime estimate per frame (what
mac80211's `ieee80211_calc_expected_tx_airtime()` does) plus AQL-style
limits, rather than a bigger driver constant.

Background on sequence numbers: `mt7925_mac_write_txwi()` hands the host's
802.11 sequence number to the firmware (`MT_TXD3_SN_VALID`) only for frames
marked `IEEE80211_TX_CTL_INJECTED`; the firmware numbers all others itself,
while LinuxKPI assigns net80211's sequence number
(`ieee80211_output_seqno_assign()`) and takes the ADDBA start sequence from
net80211 (`params.ssn = tap->txa_start`). Linux avoids the question with
802.3 encapsulation offload (`SUPPORTS_TX_ENCAP_OFFLOAD`), where the
firmware owns the whole header. The counters above show no BA trouble, but
this is worth keeping in mind.

### Reading the mt76 debugfs on FreeBSD

The modules build without debugfs by default; `MT76_DEBUGFS=1` and
`MT7925_DEBUGFS=1` turn it on, and two upstream bugs then stop
`if_mt7925.ko` from loading:

1. `sys/modules/lindebugfs/Makefile` does not list
   `debugfs_create_devm_seqfile` (added in 3521cce445d4) in `EXPORT_SYMS`,
   so the symbol stays local (`nm` shows `t`) and is undefined for callers.
2. `mt7925/debugfs.c` has no `MODULE_DEPEND(mt7925_pci, lindebugfs, ...)`
   (only mt76_core declares one), and the kernel linker resolves symbols only
   through a module's own dependencies: `debugfs_create_file undefined`.

Since lindebugfs could not be swapped while amdgpu used it, the test carried
a renamed private copy of the helper in mt76_core instead of fixing 1.
Then:

```sh
sudo kldload lindebugfs
mkdir -p /tmp/debug && sudo mount -t lindebugfs lindebugfs /tmp/debug
sudo dd if=/tmp/debug/mt76/tx_stats bs=65536 2>/dev/null
```

`cat` fails on these files with EOPNOTSUPP, `dd` with a large block works.

3. The `mt76` debugfs directory survives `kldunload`: mt76 creates it under
   `wiphy->debugfsdir` (the debugfs root on FreeBSD), and nothing removes it
   the way cfg80211 does on Linux. After a reload, reading an old entry
   panics (page fault in `seq_read()` calling a show function from the
   unloaded module). Fixed by commit 11, which keeps the directory and
   removes it in `mt76_unregister_device()`/`mt76_unregister_phy()`
   (`linux_80211.c` is in the kernel and lindebugfs is a module, so
   LinuxKPI itself cannot create per-wiphy directories).


### TCP RX: every ACK goes out alone

With the airtime estimate in place, TCP RX stays at 72 to 79 Mbit/s:

| Check | Result |
|---|---|
| `iperf3 -R -w 4M` | 75 Mbit/s, same as default: not the receive window |
| `netstat -s -p tcp` delta | no out-of-order growth; 315000 ACK segments sent |
| frames sent by the laptop during a 10 s TCP RX run | 31642 (3200/s) |
| UDP RX at 300 Mbit/s offered, alone | 252 Mbit/s |
| same, plus a 64-byte UDP uplink at 3300 packets/s (1.4 Mbit/s, the ACK rate) | 45 Mbit/s |

So a small uplink stream at the TCP ACK rate takes most of the airtime:
each of those frames costs far more than a 64-byte frame should.

The cause: LinuxKPI sets `IEEE80211_TX_CTL_REQ_TX_STATUS` on every frame
(`lkpi_80211_txq_tx_one()`). For a frame that asks for status, mt76
allocates a packet id (`mt76_tx_status_skb_add()`, up to 127 per station)
and mt7925 sets `MT_TXD3_BA_DISABLE` and clears hardware A-MSDU
(`mt7925_mac_write_txwi()`): the frame leaves outside the block-ack session,
alone, and is acknowledged on its own. Bulk TX escapes partly (past 127
outstanding frames the id table is full and frames aggregate again); a TCP
ACK stream never has 127 outstanding, so every ACK is sent alone. mac80211
only requests status when someone waits for it.

Fix (commit 9 below): request status only for EAPOL, `M_TXCB` and non-data
frames; frames that come back with no status information are not counted as
TX errors.

Measured (5 GHz channel 100, stock mt76, 10 s runs):

| Test | Before | After | Linux, same AP |
|---|---|---|---|
| TCP RX | 72 to 79 | 308, 289, 314 | 426 |
| TCP TX | 232 to 254 | 509, 483, 474 | 577 |
| ping under load, RX / TX | 24 / 40 to 75 ms | 11 to 13 / 24 ms | |
| UDP RX with the 3300 pkt/s small uplink | 45 | 242 | |

WPA2 still associates (EAPOL keeps its status request); skb zones at 0 in
use after 440000 allocations. `ifconfig wlan0 list sta` still shows 360M:
net80211's rate is never updated from the firmware.

The `tx_stats` A-MPDU histogram cannot help here: its range registers
(`MT_MIB_ARNG`) read back bounds that make no sense on this chip.

### AQL experiment: correct, but no latency gain

[mt7925_aql_experiment.patch](mt7925_aql_experiment.patch) (on top of the
series, not part of it) adds mac80211-style Airtime Queue Limits to
LinuxKPI: each dequeued frame's `tx_time_est` is charged to its station and
AC and to a device total, refunded in `_lkpi_ieee80211_free_txskb()` (every
TX status and dropped frame goes through it, like mac80211's
`ieee80211_report_used_skb()`), and `linuxkpi_ieee80211_next_txq()` skips a
station above 5 ms pending (12 ms while the device total is under 24 ms),
mac80211's defaults. `sysctl compat.linuxkpi.80211.aql` switches the limit
at run time; `dump_stas_queues` shows the pending airtime.

| AQL | TCP TX | ping under TX load | TCP RX | ping under RX load |
|---|---|---|---|---|
| on | 485, 483 | 31, 35 ms | 323, 324 | 11, 13 ms |
| off | 523 | 21 ms | 323 | 14 ms |

The accounting holds: pending airtime returns to 0 on every AC when idle,
no skb leak after 3.2 million allocations. During a TX run the station
stays at 7 to 16 ms pending and LinuxKPI's TID 0 queue is almost always
empty, so the latency under load is not in LinuxKPI's queues and AQL cannot
remove it; it costs 5 to 8% of TX. Linux pairs AQL with fq_codel in
mac80211's TXQs, which LinuxKPI does not have; and our estimate uses
net80211's stale rate (360M), so it overstates airtime. Not proposed.

### iwlwifi regression test (X1 Carbon Gen 12)

The series changes LinuxKPI, which every LinuxKPI wireless driver shares
(iwlwifi, rtw88, rtw89, mt76): only rows 2 to 4 are mt76 or lindebugfs
specific. Rows 8 and 9 run on every frame of every driver that uses
mac80211 TXQs: iwlwifi's mvm dequeues with `ieee80211_tx_dequeue()`
(`mvm/mac80211.c`) and gets status requests decided by row 9. Row 1 (idr)
is also used by drm.

Laptop: Meteor Lake CNVi Wi-Fi (8086:7e40, `if_iwlwifi`, ax210 firmware
package), `hw_crypto=1` from `/boot/loader.conf.d`. Two kernels built on
bigone from the same base, stock main 584f44221f45 and the same base with
the 9 commits cherry-picked (identical in `git range-diff`). Main
83c8ec72ac6a does not boot on this laptop at all (stops between the loader
and the kernel, with nothing logged); that is a separate problem, not
investigated here.

Pinned to the same AP (2.4 GHz channel 11, HT20, -48 dBm), 10 s TCP runs
to a wired host, Mbit/s:

| Kernel | TCP TX | TCP RX |
|---|---|---|
| stock 584f44221f45 | 77.7, 93.4, 86.4, 97.6 | 52.8, 28.6, 42.4 |
| + series | 88.1, 95.3, 91.6, 93.4 | 55.9, 56.4, 48.6 |

No regression: the series is in the same range or better. On both kernels:
no iwlwifi or LinuxKPI message in `dmesg`, WPA2 association, 0 skbs in use
afterwards, and the same slow reassociation after `wpa_cli reassociate`
(still `ASSOCIATING` after 12 s). An unpinned first pass showed 72 and
75 Mbit/s TX on the series kernel: channel noise, the pinned runs above
do not reproduce it. Not covered: 5 GHz, rtw88 and rtw89.

### Suspend and resume

A PCI device driver gets two calls around a system sleep: suspend, to save
its state and quiesce the hardware, and resume, to bring it back. Linux's
mt7925 has both (`mt7925_pci_suspend()` and `_mt7925_pci_resume()` in
`sys/contrib/dev/mediatek/mt76/mt7925/pci.c`): suspend turns on the chip's
deep sleep, tells the firmware the host is going away (the "HIF suspend"
command, `mt76_connac_mcu_set_hif_suspend()`), stops NAPI and DMA, masks
the interrupts and hands power control to the firmware; resume does the
reverse. On Linux, mac80211 also stops the wireless side first (it removes
the interfaces and stops the device) and replays its configuration after
the driver resumed.

On FreeBSD none of it ran. The handlers sit behind
`#if !defined(__FreeBSD__) || defined(CONFIG_PM_SLEEP)` and the PM table
behind `pm_sleep_ptr()`, which LinuxKPI turns into NULL without
`CONFIG_PM_SLEEP` (`linux/pm.h`); mt76's module Makefiles defined neither
`CONFIG_PM_SLEEP` nor, by default, `CONFIG_PM`. So LinuxKPI's PCI suspend
(`lkpi_pci_suspend()`, `linux_pci.c`) found no handler, and after
suspend-to-idle the card stayed "associated" but passed no traffic until
`if_mt7925` was reloaded.

LinuxKPI already has the mac80211 part: the `lkpi80211_pm` child device
(`linuxkpi_80211_pm.c`). Attached under a driver, it wraps the driver's PCI
suspend and resume: on suspend it runs `ieee80211_suspend_all()`, removes the
interfaces and stops the device, then calls the driver's handler; on resume
it calls the driver first, then starts the device, adds the interfaces back
and runs `ieee80211_resume_all()`. iwlwifi uses it through one
`DRIVER_MODULE()` line (`lkpi_iwlwifi_pm.c`).

Commit 12 does the same for mt7925. `mt76_core` sets `MT76_CONFIG_PM`
(`CONFIG_PM`: the HIF suspend command is in `mt76_connac_mcu.c`, built
into `mt76_core`). `mt7925` sets the new `MT76_CONFIG_PM_SLEEP`
(`CONFIG_PM_SLEEP` only), and the new `lkpi_mt7925_pm.c` attaches
`lkpi80211_pm`. `CONFIG_PM` in `mt7925` would also build its mac80211
`.suspend` and `.resume` ops. LinuxKPI calls those with
`compat.linuxkpi.80211.suspend_type` bit 2, and `mt7925_mcu_set_suspend_iter()`
then dereferences `wiphy->wowlan_config`, which LinuxKPI never sets. No mt76
header changes layout with either flag, so the modules still agree. The
other mt76 drivers keep the default (off): they have no `lkpi80211_pm`
child, so their handlers would run with net80211 still active.

Test (2026-11-16, `zbook` branch kernel, Xorg, dock and a USB KVM attached,
`zzz`, woken with the space key). After resume, every USB Ethernet interface
was taken down so that the ping could only go over `wlan0`:

| Modules | After resume |
|---|---|
| without commit 12 | `wlan0` "associated", no traffic after 30 s, still none 7 min later, no link change logged |
| with commit 12 | `wlan0` goes down and up by itself, ping to the gateway OK 10 s after resume, no reload |

Three suspends in a row (2026-11-16, same boot, no Xorg, amdgpu loaded):
all three resume, and after the third, with every USB Ethernet down, Wi-Fi
reaches the gateway and the Internet; no mt7925 error in the log. Only the
check after the third isolated Wi-Fi (after the first two the dock's
adapter had come back as `dock0` before the ping).

Not tested: suspend without amdgpu, WoWLAN (LinuxKPI's `suspend_type` 2), and the USB attachment of mt7925.

## How to reproduce

All measurements were made on main 6e87733f73ff, because a full
`buildkernel` of newer main then failed in the ZFS module. The series was
rebased on main 83c8ec72ac6a (2026-11-12) without conflicts (`git range-diff`:
all 9 patches identical); there each commit builds, and a full `buildkernel`
with modules succeeds again. Rerun on the laptop with that kernel: TCP TX
530/483, RX 325/326 Mbit/s, ping under load 12 to 24 ms, UDP RX 243 Mbit/s
with the small uplink, no skb leak, amdgpu still loads.
The page pool code is compiled into the kernel (`options COMPAT_LINUXKPI`), so
the test needs a kernel, not just modules.

```sh
cd ~/freebsd-mt76
git am ~/myscripts/FreeBSD/docs/mt7925/*.patch
env MAKEOBJDIRPREFIX=$HOME/obj-mt76 make -j32 buildkernel \
    KERNCONF=GENERIC-NODEBUG WITHOUT_CCACHE_BUILD=yes
sudo env MAKEOBJDIRPREFIX=$HOME/obj-mt76 make installkernel \
    KERNCONF=GENERIC-NODEBUG INSTKERNNAME=kernel.mt76

# mt76 is not in sys/modules/Makefile: build it against that kernel
K=$HOME/obj-mt76$HOME/freebsd-mt76/amd64.amd64/sys/GENERIC-NODEBUG
for d in core mt7925; do
  (cd sys/modules/mt76/$d && env CCACHE_DISABLE=1 \
     MAKEOBJDIRPREFIX=$HOME/obj-mt76-mod make WITHOUT_CCACHE_BUILD=yes \
     SYSDIR=$HOME/freebsd-mt76/sys KERNBUILDDIR=$K)
done
sudo install -m 555 $HOME/obj-mt76-mod$HOME/freebsd-mt76/amd64.amd64/sys/modules/mt76/core/mt76_core.ko \
    $HOME/obj-mt76-mod$HOME/freebsd-mt76/amd64.amd64/sys/modules/mt76/mt7925/if_mt7925.ko \
    /boot/kernel.mt76/

sudo pkg install wifi-firmware-mt76-kmod-mt7925
sudo nextboot -k kernel.mt76 -e compat.linuxkpi.skb.mem_limit=1 \
    -e compat.linuxkpi.80211.hw_crypto=1
# (with the patched firmware package the two -e are not needed)
# WPA2 config: ctrl_interface=/var/run/wpa_supplicant + network={ssid psk}
sudo shutdown -r now

# after the reboot
sudo kldload mt76_core if_mt7925
sudo ifconfig wlan0 create wlandev mt79250 up
sudo ifconfig wlan0 scan
sudo wpa_supplicant -B -i wlan0 -c /etc/wpa_supplicant.conf
sudo dhclient wlan0
```

## Alternative: OpenBSD mwx(4)

OpenBSD's native `mwx(4)` (claudio@, `if_mwx.c` rev 1.49, ISC licence)
supports MT7921 and MT7925, but 11n, 11ac and 6 GHz are under `#if NOTYET`:
it is 11a/b/g only, 54 Mbit/s at best.
Its firmware is the linux-firmware files renamed.
A port would follow the iwx(4) precedent (2ad0f7e91582, 2025), but it would
start slower than what the LinuxKPI driver already scans with.

## Commits to land, in order

All changes are on branch
[olivier-mt7925](https://github.com/ocochard/freebsd-src/compare/main...olivier-mt7925)
(rebased on main 83c8ec72ac6a and force-pushed 2026-11-12), one commit per row;
each row links its `git format-patch` file in [mt7925/](mt7925/), and
[mt7925_wifi_series.patch](mt7925_wifi_series.patch) is the whole series as one
diff. Every commit builds (kernel and mt76 modules) on its own.
Almost all of this code is bz@'s (LinuxKPI 802.11, skbuff, page pool, mt76
imports: 178 of the `linux_80211.c` commits since 2024), so he reviews all
rows; lindebugfs also had dumbbell@ (Jean-Sébastien Pédron) on 3521cce445d4.

| # | Commit | Patch | Files | Status | Depends on |
|---|---|---|---|---|---|
| 1 | LinuxKPI: idr: allow lookups after idr_destroy() (fixes a panic in mt76 station teardown) | [0001](mt7925/0001-LinuxKPI-idr-allow-lookups-after-idr_destroy.patch) [ba0f6fb2ba5e](https://github.com/ocochard/freebsd-src/commit/ba0f6fb2ba5e) | `linux_idr.c` | done, tested: forced BSS switch no longer panics | nothing |
| 2 | lindebugfs: export debugfs_create_devm_seqfile() (implemented in 3521cce445d4, missing from `EXPORT_SYMS`) | [0002](mt7925/0002-lindebugfs-export-debugfs_create_devm_seqfile.patch) [dab1e77938cf](https://github.com/ocochard/freebsd-src/commit/dab1e77938cf) | `sys/modules/lindebugfs/Makefile` | done, tested: the debugfs-enabled `if_mt7925.ko` loads against it (rebased kernel) | nothing |
| 3 | mt76: mt7925: depend on lindebugfs when debugfs is built | [0003](mt7925/0003-mt76-mt7925-depend-on-lindebugfs-when-debugfs-is-bui.patch) [f38f6c8c4a44](https://github.com/ocochard/freebsd-src/commit/f38f6c8c4a44) | `mt7925/debugfs.c` | done, tested: `if_mt7925.ko` loads with `MT7925_DEBUGFS=1` | 2 |
| 4 | mt76: mt7925: do not hang kldload when hardware init fails | [0004](mt7925/0004-mt76-mt7925-do-not-hang-kldload-when-hardware-init-f.patch) [2ade974f85db](https://github.com/ocochard/freebsd-src/commit/2ade974f85db) | `mt7925/init.c` | done, tested: attach returns ENXIO, `kldunload` works | nothing |
| 5 | LinuxKPI: skbuff: make napi_consume_skb() free the skb (was an empty `SKB_TODO()`, leaked every mt7925 TX skb) | [0005](mt7925/0005-LinuxKPI-skbuff-make-napi_consume_skb-free-the-skb.patch) [682cda87117a](https://github.com/ocochard/freebsd-src/commit/682cda87117a) | `skbuff.h` | done, tested: 0 skbs in use after 636000 allocations | nothing |
| 6 | LinuxKPI: page pool: work without PAGE_IS_LKPI_PAGE (side table for pool pages; skb free returns recycled frags and heads to the pool) | [0006](mt7925/0006-LinuxKPI-page-pool-work-without-PAGE_IS_LKPI_PAGE.patch) [740c0eae540f](https://github.com/ocochard/freebsd-src/commit/740c0eae540f) | `linuxkpi_page_pool.c`, `linux_skbuff.c` | done, tested; a stopgap until bz@'s `struct page` rework, discuss before sending | nothing |
| 7 | LinuxKPI: skbuff: cache skb data allocations below mem_limit (size-aligned UMA zones instead of one `contigmalloc()` per skb) | [0007](mt7925/0007-LinuxKPI-skbuff-cache-skb-data-allocations-below-mem.patch) [8d66c6f3178b](https://github.com/ocochard/freebsd-src/commit/8d66c6f3178b) | `linux_skbuff.c` | done, tested: no `contigmalloc()` in the TX path, throughput no longer decays | 6 (same file) |
| 8 | LinuxKPI: 802.11: set an airtime estimate on dequeued frames (mt76 capped each station at 16 frames in flight) | [0008](mt7925/0008-LinuxKPI-802.11-set-an-airtime-estimate-on-dequeued-.patch) [937a34e422ab](https://github.com/ocochard/freebsd-src/commit/937a34e422ab) | `linux_80211.c` | done, tested: TCP TX 36 to 232-254 Mbit/s with the stock driver; no iwlwifi regression | nothing |
| 9 | LinuxKPI: 802.11: request TX status only when needed (mt76 sends status frames outside the BA session); a missing status is not a TX error | [0009](mt7925/0009-LinuxKPI-802.11-request-TX-status-only-when-needed.patch) [5182efbe747d](https://github.com/ocochard/freebsd-src/commit/5182efbe747d) | `linux_80211.c` | done, tested: TCP RX 79 to 289-314, TX 474-509 Mbit/s; WPA2 still associates; no iwlwifi regression | 8 (same file) |
| 10 | mt76: mt7921: do not hang kldload when hardware init fails (same wait as mt7925; mt7915 and mt7996 register synchronously before their wait, so they cannot hang) | [0010](mt7925/0010-mt76-mt7921-do-not-hang-kldload-when-hardware-init-f.patch) [f322198bba6a](https://github.com/ocochard/freebsd-src/commit/f322198bba6a) | `mt7921/init.c` | done, builds; no mt7921 hardware to run it | nothing |
| 11 | mt76: remove the debugfs directory when the device goes away (it stayed after `kldunload`; reading it after a reload panicked) | [0011](mt7925/0011-mt76-remove-the-debugfs-directory-when-the-device-go.patch) [c2a848cc904e](https://github.com/ocochard/freebsd-src/commit/c2a848cc904e) | `mt76.h`, `debugfs.c`, `mac80211.c` | done, tested: three load/read/unload cycles, the directory goes and comes back, no panic | 3 |
| 12 | mt76: mt7925: enable suspend and resume (the Linux PCI PM handlers were compiled out; attach `lkpi80211_pm` as iwlwifi does) | [0012](mt7925/0012-mt76-mt7925-enable-suspend-and-resume.patch) [178556dca3e1](https://github.com/ocochard/freebsd-src/commit/178556dca3e1) | `sys/modules/mt76/Makefile.inc`, `core/Makefile`, `mt7925/Makefile`, new `mt7925/lkpi_mt7925_pm.c` | done, tested: Wi-Fi passes traffic 10 s after suspend-to-idle, no reload; without it none after 7 min | nothing |

Rows 8 and 9 change behaviour for every LinuxKPI wireless driver: tested
with iwlwifi (see the iwlwifi regression test), not with rtw88 or rtw89.
Still open, no commit yet: a page-crossing DMA map that works without the
`skb.mem_limit=1` tunable (until then the firmware package sets it, see
[Boot settings from the firmware package](#boot-settings-from-the-firmware-package)),
flow queueing and AQL in LinuxKPI.

## Boot settings from the firmware package

The series still needs two loader tunables, and both are off by default on
purpose:

- `compat.linuxkpi.80211.hw_crypto=1`: bz@ added hardware crypto offload
  in 11db70b6057e (2025-02-18) behind a tunable that "remains off until
  wider testing has shown no problems". Without it LinuxKPI disables RX
  A-MPDU.
- `compat.linuxkpi.skb.mem_limit=1`: keeps every LinuxKPI skb below 4 GB,
  machine-wide, because busdma cannot bounce a multi-page buffer as one
  segment (e6c91f8e5be6). Commit 7 of the series makes it cheap.

FreeBSD enables them per chip through the firmware package:
`net/wifi-firmware-kmod/Makefile.inc` writes `/boot/loader.conf.d/` files
for the flavours a port lists in `COMPAT_LINUXKPI_HWCRYPTO_HT_VHT`
(iwlwifi: `22000 ax210 bz`) and for ports that set
`COMPAT_LINUXKPI_SKB_MEM_LIMIT` (rtw88, rtw89). The mt76 firmware port set
neither. [mt7925_wifi_firmware_port.patch](mt7925_wifi_firmware_port.patch)
adds `COMPAT_LINUXKPI_SKB_MEM_LIMIT=1` (every mt76 PCI chip sets a 32-bit
DMA mask: mt7615, mt7915, mt7921, mt7925; mt7996 36-bit data, 32-bit
coherent) and `COMPAT_LINUXKPI_HWCRYPTO_HT_VHT= mt7921 mt7925` (mt7925
tested; mt7921 at the reviewer's request, untested, no hardware; the
mt7921 flavour also carries the MT7922 firmware, there is no mt7922
flavour), with `PORTREVISION=1`. Poudriere `testport` and `bulk` pass; the
mt7925 and mt7921 packages each install `<flavour>.conf` (`mem_limit=1`)
and `mt76-<flavour>.conf` (`hw_crypto=1` and the 11n/11ac enables). portlint reports the same structural errors as
the unmodified port (child Makefile of a shared `Makefile.inc`) plus a
false "new ports should not set PORTREVISION". Submitted as
[PR 300731](https://bugs.freebsd.org/bugzilla/show_bug.cgi?id=300731)
(current patch: attachment 279329, the same file). bz@ (assignee) asked
whether the page pool's `GFP_DMA32` makes `mem_limit` unneeded, whether
`lkpi_pci_nseg1_fail` counts failures, and how the idr panic is avoided.
Answered on 2026-12-20: the page pool only covers RX, the firmware download
fails with 20 `nseg1` failures without the tunable (see blocker 3), and the
idr fix is the first commit of #125. Waiting for his maintainer feedback.

Tested on the laptop: with the new package installed and the series kernel
booted by a plain `nextboot -k` (no `-e`), `kenv` shows both tunables from
`/boot/loader.conf.d/`, the firmware loads (`lkpi_pci_nseg1_fail: 0`),
A-MPDU is on, and TCP TX/RX on channel 100 is 463/324 Mbit/s.

## Next steps

1. Send the series to bz@ (iwlwifi tested, no regression). Suspend and
   resume work since commit 12 (see [Suspend and resume](#suspend-and-resume)).
   AQL alone did not lower latency under load
   (see the AQL experiment); a real fix needs flow queueing (fq_codel) in
   LinuxKPI's TXQs and the firmware's TX rate in net80211.
2. Regdomain: set the country automatically (`wlan_regdomain`/`country` in
   rc.conf) and document it; `country FR` was enough for channel 100.
3. The wiki's "LinuxKPI IDR updates" was at least the teardown panic fixed
   above; audit the other idr entry points (`idr_replace`, `idr_alloc*`) for
   the same use-after-destroy.
4. Fix the DMA mapping properly instead of relying on the loader tunable:
   either set `mem_limit` from the device's DMA mask, or let
   `dma_map_single()` handle multi-segment and non-contiguous buffers.
5. Rebase on current main, retest, and send to bz@ (owner of LinuxKPI 802.11
   and the page pool work) as input for his `struct page` rework: the side
   table is a stopgap until `PAGE_IS_LKPI_PAGE` exists, not a replacement.
6. The init-failure hang fix and the idr fix stand on their own: extend the
   hang fix to mt7915, mt7921 and mt7996, and submit both separately.
7. Report results on PR 273623 (mt76 meta-bug).

## Test log

| Date | Kernel | Result |
|---|---|---|
| 2026-11-12 | stock, modules built by hand | page pool warning, MCU timeouts, `hardware init failed`, kldload hung, reboot |
| 2026-11-12 | kernel.mt76: page pool side table + init fix | MCU replies, `Failed to send patch: -12` x10, attach returns ENXIO, kldload returns |
| 2026-11-12 | kernel.mt76 + `compat.linuxkpi.skb.mem_limit=1` | firmware up, `mt79250` registered, wlan0 scan lists 2.4 and 5 GHz APs |
| 2026-11-12 | same | WPA2 on 2.4 GHz HT20: 27.8/26.2 Mbit/s; forced BSS switch: error 95 then panic in `idr_remove()` |
| 2026-11-12 | same + idr fix | WPA2 on 5 GHz VHT80: 22.4/35.4 Mbit/s; disconnect, reconnect, BSS switch and `kldunload` clean |
| 2026-11-12 | same + `compat.linuxkpi.80211.hw_crypto=1` | `ampdu` on; 5 GHz 26.0/51.7, 2.4 GHz 23.1/35.3 Mbit/s; UDP TX 66.7 Mbit/s |
| 2026-11-12 | Ubuntu, Linux 7.0.0-43 | same APs: 152/139 (2.4 GHz), 199/195 (5 GHz far), 577/426 Mbit/s (5 GHz ch 100 near) |
| 2026-11-12 | kernel.mt76, debugfs modules, `country FR` | mt76 `tx_stats`: BA miss 0; TCP Retr 0, `-P 4` 34 total, 390 ms ping under load; ch 100 VHT80: 41.5/74.9 Mbit/s |
| 2026-11-12 | same, DTrace + `xmit-queues` sampling | DMA ring holds 0 to 3 frames under load: mt76 non-AQL cap of 16 frames |
| 2026-11-12 | same + `MT_MAX_NON_AQL_PKT` 256 | 69.4/77.9 Mbit/s; then panic reading a stale debugfs entry after module reload |
| 2026-11-12 | same + cap 4096 | TCP TX 230 once on fresh memory, then 35 to 42; `contigmalloc()` 7.4 s of 8 s; UDP RX 274, TCP RX 84 |
| 2026-11-12 | + cached DMA32 skb zones | no `contigmalloc()`; cap 16: 36/67; cap 4096: 227/160/237 TX, 78 RX; 490000 skbs leaked |
| 2026-11-12 | + `napi_consume_skb()` fix | no leak; cap 4096: TX 165/276/195, RX 72 Mbit/s |
| 2026-11-12 | + `tx_time_est` estimate, stock cap 16 | TX 244/254/232, RX 79 Mbit/s; ping under load 40 to 75 ms; no leak |
| 2026-11-12 | same, TCP RX diagnosis | `-w 4M` no change; UDP RX 252 drops to 45 with a 3300 pkt/s small uplink: status-requested frames leave outside the BA session |
| 2026-11-12 | + TX status only when needed | TCP TX 509/483/474, RX 308/289/314 Mbit/s; ping under load 11 to 24 ms |
| 2026-11-12 | series rebased on main 83c8ec72ac6a | TCP TX 530/483, RX 325/326 Mbit/s; ping under load 12 to 24 ms; debugfs modules load; no leak |
| 2026-11-12 | + AQL experiment | AQL on: TX 485/483, ping under TX load 31 to 35 ms; off: TX 523, 21 ms; RX 323 both; counters back to 0 |
| 2026-11-12 | iwlwifi, X1 Carbon, stock vs series on 584f44221f45 | same AP: TX 78-98 vs 88-95, RX 29-53 vs 49-56 Mbit/s; no new messages, no leak |
| 2026-11-12 | suspend-to-idle with mt7925 (no PM handlers) | laptop wakes on a key, but NVMe controller fails and no traffic passes on any interface; mt7925 logs nothing; blocked by the platform |
| 2026-11-12 | patched firmware package, no `-e` tunables | both tunables from `/boot/loader.conf.d/`; TCP TX 463, RX 324 Mbit/s |
| 2026-11-16 | `zbook` branch, suspend-to-idle, commit 12 | Wi-Fi ping OK 10 s after resume, no reload |
| 2026-11-16 | same, without commit 12 (control) | associated, no traffic 30 s and 7 min after resume |
| 2026-11-16 | commit 12, three suspends in a row, no Xorg | all resume; Wi-Fi alone OK after the third (gateway and Internet) |
