# Review: pr/lkpi-mt7925 (7 commits on freebsd/main ab60823017a7, 2026-12-10)

5ede9570a48706d69c6b30e341a14d44c8294ff8 ("LinuxKPI: idr: allow lookups after idr_destroy()")
4c3820dd5e3d990ffcd07191e2104e04ec50d588 ("lindebugfs: export debugfs_create_devm_seqfile()")
bf108e595b881ba8626a38422adaaea9e92a5b13 ("LinuxKPI: skbuff: make napi_consume_skb() free the skb")
6ae5b626bbbfa71e639cbcdea8474fc71ad8ab6b ("LinuxKPI: page pool: work without PAGE_IS_LKPI_PAGE")
b990887df35a519299960fab3d5d7bee5810bd96 ("LinuxKPI: skbuff: cache skb data allocations below mem_limit")
4256a2d0499dc28f1bbef7df04f9be18e8783194 ("LinuxKPI: 802.11: set an airtime estimate on dequeued frames")
7b2a52bfc99b9e0e6c34084919e43392bf4ee1d7 ("LinuxKPI: 802.11: request TX status only when needed")

## Serious bugs

I found no new runtime bug in the seven commits. I found one pre-existing bug, which these commits now make reachable:

POSTCR-6ae5b626bbbfa71e639cbcdea8474fc71ad8ab6b-1: pre-existing: linuxkpi_skb_copy() copies skb->len (head plus frags) from the linear buffer and then appends the frags again, so skb_linearize() of a nonlinear skb corrupts it and can overflow it

Details: in sys/compat/linuxkpi/common/src/linux_skbuff.c, linuxkpi_skb_copy() does:

    skb_put(new, skb->len);
    memcpy(new->head, skb->data - headroom, headroom + skb->len);
    ... skb_put_data(new, skb_frag_address(frag), frag size) for each frag

skb->len includes data_len, so the memcpy reads data_len bytes past the head data. The frags then land after that, at headroom + len rather than headroom + headlen. The result is len + data_len long, and the frag data is offset by garbage. The new buffer is (end - head) + data_len bytes. The puts need headroom + headlen + 2 * data_len. Whenever data_len is larger than the old tailroom, __skb_put() hits its KASSERT (INVARIANTS) or memcpy() writes past the allocation.

How it is reached: lkpi___skb_linearize() calls skb_copy(). mt7925_mcu_rx_event() (mt7925/mcu.c:617) calls skb_linearize() on every MCU event. Since 6ae5b626 the page pool hands out RX buffers. An MCU event longer than one MT_RX_BUF_SIZE (2048) buffer becomes rx_head plus frags (mt76_add_fragment()). Its first buffer is filled to SKB_WITH_OVERHEAD(), which leaves a tailroom of only the shared-info overhead. The second fragment is then corrupted, and overflows if it is longer than that overhead. Before this series no RX buffers were posted, so the path was dead for mt76.

Origin: the bug came in with 349b042b9005 ("LinuxKPI: skbuff: start implementing skb_copy()", 2022-04-15). The fix is to copy headroom + skb_headlen(skb) and put skb_headlen(skb) before appending the frags.

I don't know how often the firmware sends an MCU event longer than about 1.7 KB.

## Commit-message and comment claims

- 5ede957: "On Linux idr_destroy() leaves an empty, usable idr" is verified: Linux lib/radix-tree.c says "After this function is called, the IDR is empty, and may be reused". "Cleaning a station twice" is plausible from the code: mt76_reset_device() runs mt76_wcid_cleanup() on every registered wcid (mac80211.c:894), and mt792x_remove_interface() (mt792x_core.c:192) or mt7925 sta removal (mt7925/main.c:1187) cleans the same wcid again. The second pass ends in idr_remove() and idr_get_next() through mt76_tx_status_skb_get(), which the patch now guards. The fix only covers lookups: idr_alloc() and idr_replace() after idr_destroy() still lock a destroyed mutex, while Linux allows reuse. mt76 calls mt76_wcid_init() before reusing a wcid, so this does not bite here. It fits with de87d1678ddc.
- 4c3820d: verified. 3521cce445d4 touched only lindebugfs.c and debugfs.h, and mt76/debugfs.c:124 calls the function.
- bf108e5: the leak is verified. LinuxKPI tx_status_ext() puts the skb on txstat->free_list (linux_80211.c, end of linuxkpi_ieee80211_tx_status_ext()), and mt7925_mac_tx_free() frees that list only through napi_consume_skb(). The TXRX_NOTIFY RX skb in mt7925_queue_rx_skb() was leaking too. The Linux behaviour ("budget only selects the NAPI cache") is verified in net/core/skbuff.c napi_consume_skb(). The NULL check is redundant (kfree_skb() already accepts NULL) but harmless.
- 6ae5b626: verified. The old !PAGE_IS_LKPI_PAGE linuxkpi_page_pool_alloc_frag() returned NULL, so mt76_dma_rx_fill() posted nothing. The hash key matches on both sides: alloc_page()'s vm_page and virt_to_head_page() of page_address() + offset.
- b990887: "takes milliseconds" is unverified (no measurement given). The change applies only when compat.linuxkpi.skb.mem_limit != 0 (default 0). Alloc and free pick the same zone: both use end - head, and nothing else writes skb->head or skb->end (checked in compat and contrib). The NULL head of a size-0 or EXTFRAG skb ends in uma_zfree(NULL) or free(NULL). The tunable is already fetched when the SYSINIT reads it, because klds register sysctls before their sysinits.
- 4256a2d: "mt76 limits frames without one to 16 in flight per station" is verified (MT_MAX_NON_AQL_PKT, tx.c:323 and 473). The code comment says "mac80211 gives every frame it dequeues an airtime estimate", which overstates it. Linux sets the estimate only when tx.sta is set and the driver advertises NL80211_EXT_FEATURE_AQL (net/mac80211/tx.c:4056). The patch also stamps frames on station-less txqs. That is harmless: only mt76 reads the field, and __mt76_tx_queue_skb() never counts station-less frames.
- 7b2a52b: "mt76 sends frames that request status outside the BA session" is verified (mt7925/mac.c:798-800: pid >= MT_PACKET_ID_FIRST sets MT_TXD3_BA_DISABLE). "As mac80211 does" is approximate. Linux requests status for data only when the socket asks for Wi-Fi status or a control-port cookie (tx.c:2944, 6531), and for most but not all mgmt frames. LinuxKPI requests it for all non-data frames plus M_EAPOL and M_TXCB, which errs on the safe side. Treating info == NULL as "no status" matches Linux, where ieee80211_tx_status_ext() returns early when status->info is NULL. M_TXCB frames always request status now, so net80211 callbacks still get the real result.

## Further comments

- 4256a2d: LinuxKPI has no AQL, so once every dequeued frame carries an estimate, mt76's non-AQL counter was the only per-station limit on frames in flight, and it no longer applies. Frames in flight are now bounded only by the hardware ring and the token pool. That costs latency (bufferbloat), not correctness.
- 7b2a52b runs in the common TX path, so it affects every LinuxKPI Wi-Fi driver. net80211's AMRR, which linuxkpi_ieee80211_tx_status_ext() feeds, now gets completions only for mgmt and EAPOL frames. As a result ni_txrate (shown as isi_txmbps in `ifconfig list sta`) and the rate behind 4256a2d's estimate stop following data traffic. Only reporting is affected: no driver takes its rate from ni_txrate. For rtw88 it also stops asking firmware for a TX report on every frame, which matches Linux.
- 6ae5b626: every RX buffer is DMA-mapped on allocation and unmapped on free, with no recycling, and every allocation, free and get_dma_addr takes one global mutex. That is acceptable for a first version. The PAGE_IS_LKPI_PAGE branch of lkpi_skb_free_extfrag() still sends recycled heads to skb_free_frag() without unmapping them, but that branch is never compiled: nothing defines PAGE_IS_LKPI_PAGE.

## Rebase (2026-12-10)

Rebased from 6dc19a71f70c onto ab60823017a7: range-diff all `=`. Main changes
in the same files re-read: de87d1678ddc (idr_remove() returns NULL for an
unallocated id) does not cover the idr commit (the panic is the lock of the
destroyed mutex); 7a5d7dfa3f50, 382da2d53b96, b98a1046153e, f1d766ff3ff7 do
not touch the TX status or dequeue hunks. linuxkpi, linuxkpi_wlan,
lindebugfs build. Not run on hardware after the rebase.

VERDICT: ready

Pushed 2026-12-10: #125 head 61b902cdfa51 on main bfd112291398; range-diff
against the reviewed commits shows only the added Pull Request: trailers.
