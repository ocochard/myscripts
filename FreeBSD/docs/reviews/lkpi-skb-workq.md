# Review: pr/lkpi-skb-workq (3 commits on freebsd/main bfd112291398, 2026-12-10)

Reviewed at 61b902cdfa51..54685eed242c (on #125); the branch commits
2d367b866bf1, e8271c268de4, 08ae09df53e8 have the same patch-ids.

f0b748d786c4497baffa5df471d1d4464b2fe7ff ("LinuxKPI: skbuff: fix the offset in skb_frag_address()")
daa5b0988db775a05f7b69a1cddfc4d19fc22434 ("LinuxKPI: skbuff: copy only the linear part in skb_copy()")
54685eed242c7e91ab48944ec5fd373d75e7efed ("LinuxKPI: 802.11: destroy the workqueue when the hw is freed")

No serious bug introduced by these three commits.

POSTCR-54685eed242c7e91ab48944ec5fd373d75e7efed-1: pre-existing: linuxkpi_ieee80211_iffree() frees lhw->ic before stopping and draining rxq_task and before flushing lhw->rxq, so rxq_task (ieee80211_input_mimo_all(lhw->ic)) or the flush loop's ieee80211_free_node() (ni->ni_ic) uses a NULL or freed ic
POSTCR-daa5b0988db775a05f7b69a1cddfc4d19fc22434-1: pre-existing: mt7925_mcu_rx_event() reads rxd, a pointer into skb->data taken before skb_linearize(), after linearize has freed the old head (upstream mt76 bug)

Details

POSTCR-54685eed242c...-1 (pre-existing, from 759a996d610d "LinuxKPI: 802.11:
implement a deferred RX path", 2024). iffree runs `free(lhw->ic); lhw->ic = NULL;`
and only afterwards sets rxq_stopped, cancels/drains rxq_task on
taskqueue_thread and flushes lhw->rxq. An RX frame queued by the driver
(its interrupts/NAPI still run between ieee80211_unregister_hw() and
ieee80211_free_hw()) lets rxq_task run after the free:
lkpi_80211_lhw_rxq_rx_one() calls ieee80211_input_mimo_all(lhw->ic, m)
with NULL, or ieee80211_input_mimo(ni) on a node whose ni_ic is freed.
Mbufs still queued when the flush loop runs call ieee80211_free_node(ni),
which reaches ni->ni_ic->ic_node_free on the freed ic. The window is
narrow. Fix: free lhw->ic after the rxq drain and flush. The reviewed
commit adds its destroy_workqueue() above free(lhw->ic), which is right
(ic is still valid while driver work drains), but does not change this
ordering.

POSTCR-daa5b0988db7...-1 (pre-existing upstream; Linux c948b5da6bbe,
imported in FreeBSD's mt76 updates; mt7921 is not affected because it reads
rxd after the linearize). `rxd = (struct mt7925_mcu_rxd *)skb->data;` comes
before `skb_linearize(skb)`. LinuxKPI's __skb_linearize() always swaps in
the skb_copy() buffer and frees the old head (page pool or skb_free_frag for a
build_skb RX buffer). `rxd->option` then reads freed or recycled RX memory,
and an unsolicited event can go through mt76_mcu_rx_event() or the other way
round. Linux has the same bug when pskb_expand_head() reallocates. Before
daa5b0988db7 the linearized data was also corrupt, so the path did not work
anyway. This commit makes the nonlinear event path the normal one, so this
read now matters. Fix belongs upstream: take rxd after skb_linearize().

Commit-message claims

f0b748d786c4: correct. skb_frag_t.page is a struct page *, so
`frag->page + frag->offset` stepped in units of struct vm_page. The new form
matches Linux (page_address(skb_frag_page()) + skb_frag_off()). Callers:
linuxkpi_skb_copy() (the only one with data effect), iwlwifi tx.c:1739 and
tx-gen2.c:376 (trace_iwlwifi_dev_tx_tb is an empty macro in
iwl-devtrace.h, and set_tb_with_wa uses the address only for its own
copy, while LinuxKPI never builds TX frags because skb_frag_dma_map() is
SKB_TODO). linuxkpi_ieee80211_rx() already computed
linux_page_address(page) + offset by hand, and mt76_add_fragment()
computes offset against page_address(virt_to_head_page(data)), so both
sides use the same base. No caller depended on the old behaviour.
Fixes: 2ab4a4195615 is the commit that added the expression.

daa5b0988db7: correct. skb_add_rx_frag() adds size to both len and
data_len, so the old memcpy read data_len bytes past tail and the frags
were then appended again. The buffer is end - head + data_len, and the new
writes are headroom + headlen (<= end - head) plus the sum of the frag sizes
(= data_len), so they fit. new->len ends at skb->len and new->data_len at 0,
which matches what __skb_linearize() copies back. mt7921/mt7925
*_mcu_rx_event() call skb_linearize() on every event. Fixes: 349b042b9005
introduced the skb->len copy. The other skb_copy() callers (rtw88/rtw89 probe
templates, iwlwifi TDLS, ath10k/ath12k) pass linear skbs and are unchanged.

54685eed242c: correct.
- Leak: alloc_ordered_workqueue() starts one taskqueue thread per
  ifattach and nothing freed it (6b4cac814e32).
- Linux net/mac80211/main.c ieee80211_unregister_hw() does
  destroy_workqueue(local->workqueue) (line 1742).
- LinuxKPI's cancel of an armed delayed work reads the queue:
  linux_cancel_delayed_work_sync_int() TIMER/CANCEL case and
  linux_cancel_delayed_work() both dereference
  dwork->work.work_queue->taskqueue.
- rtw89 remove runs rtw89_core_unregister() -> rtw89_core_deinit() ->
  rtw89_ser_deinit() (cancel_delayed_work_sync(&ser->ser_alarm_work), queued
  with ieee80211_queue_delayed_work()) -> rtw89_free_ieee80211_hw(). mt7921e
  and mt7925e *_unregister_device() do the same with pm->ps_work after
  mt76_unregister_device(), so destroying in ifdetach would be a
  use-after-free on those paths.
- NULL case: lhw comes from kzalloc() in linuxkpi_wiphy_new(). A failed
  wiphy_register(), a failed mt7925 init_work (register_hw never called) and
  the probe error path's mt76_free_device() all reach iffree with workq NULL.
  The ifattach `err:` path returns with workq set, and iffree destroys it.
- Drain: destroy_workqueue() sets draining, so a work function that
  requeues itself, or that calls ieee80211_queue_(delayed_)work(), is
  refused. Work that runs during the drain still has lhw->ic and all lhw
  locks (they are destroyed later in iffree). No in-tree driver calls
  ieee80211_free_hw() from a work on this queue or while holding a lock
  that such a work takes, so the drain cannot deadlock.
- A delayed work whose timer is still armed at free_hw would fire into a
  freed wq. Its dwork lives in hw->priv, which wiphy_free() frees right
  after, so that was already a use-after-free before this commit. No
  in-tree remove path was found that leaves one armed (mt76 mac_work is
  cancelled in mt792x_stop, ps_work and ser_alarm_work as above).

Further comments

- Pre-existing, latent: lkpi___skb_linearize() (9de11cc26ab6) clears the
  frag pages but leaves shinfo->nr_frags set. linuxkpi_ieee80211_rx() walks
  nr_frags and calls linux_page_address(NULL) for a linearized skb. No
  in-tree path passes one there today (mt76 dma.c linearizes RX data only
  when an NPU is active), so this has no ID. Linux sets nr_frags to 0.
- The /tmp/fbsd-official-pr worktree moved to 08ae09df53e8 during the
  review. Its three top commits (2d367b866bf1, e8271c268de4, 08ae09df53e8)
  have the same patch-ids as the reviewed ones. Code was read at
  54685eed242c.

## Earlier round, resolved

First review (destroy in linuxkpi_ieee80211_ifdetach()): LinuxKPI's cancel
of an armed delayed work reads work_queue->taskqueue, and rtw89 cancels
ser_alarm_work (mt7921e/mt7925e pm->ps_work) after ieee80211_unregister_hw():
use after free. Moved to linuxkpi_ieee80211_iffree() with a NULL check. The
same review found skb_frag_address() stepping struct pages: fixed as the
first commit.

Tested on the zbook (kernel.mt7925f3 = #138 series on ab60823017a7 + the 3
fixes): test module lkpi_skb_linearize_test PASS at fragment offsets 0 and
512 (FAIL before each fix); idle load/unload threads 891 constant (891,
892, 893 before); failed init (no firmware) x4, free_hw with workq NULL, no
panic; iperf3 over wlan0 513/331 Mbit/s. Not tested on plain main
(mt7925 needs #125/#138) nor with other LinuxKPI Wi-Fi drivers.

VERDICT: ready
