# LinuxKPI: skb_copy() duplicated the fragments of a nonlinear skb

Review: [#139](https://ron-dev.freebsd.org/FreeBSD/src/pulls/139).
Patch: [linuxkpi_skb_copy_linear.patch](linuxkpi_skb_copy_linear.patch),
two commits: `LinuxKPI: skbuff: fix the offset in skb_frag_address()` and
`LinuxKPI: skbuff: copy only the linear part in skb_copy()`.
Test module (not part of the patch):
[lkpi_skb_linearize_test/](lkpi_skb_linearize_test/).

## 1. Background

LinuxKPI lets FreeBSD build Linux drivers (Wi-Fi: iwlwifi, rtw88, rtw89,
mt76) by giving them the Linux kernel API. One piece of that API is the
**socket buffer**, `struct sk_buff` ("skb"), Linux's packet container
(`sys/compat/linuxkpi/common/include/linux/skbuff.h`).

An skb holds its bytes in two places:

- the **linear part**: one buffer from `head` to `end`. The packet starts at
  `data`; the bytes before it are the *headroom*, the free bytes after
  `tail` are the *tailroom*;
- optional **fragments**: up to `MAX_SKB_FRAGS` pages, listed in
  `skb_shinfo(skb)->frags[]` (page, offset, size). `skb_frag_address()`
  returns the address of a fragment's first byte: the page's kernel
  address plus `offset` bytes.

Two lengths describe it:

| Field | Meaning |
|---|---|
| `skb->len` | all packet bytes: linear part **plus** fragments |
| `skb->data_len` | bytes in fragments only |
| `skb_headlen(skb)` = `len - data_len` | bytes in the linear part |

An skb with fragments is *nonlinear*. `skb_linearize()` (`skbuff.h`) turns it
into a linear one; on LinuxKPI it calls `lkpi___skb_linearize()`
(`linux_skbuff.c`), which makes a linear copy with `skb_copy()`, frees the old
buffers and moves the copy's buffer into the original skb.

```mermaid
flowchart LR
  subgraph before["nonlinear skb: len 300, data_len 200"]
    H["linear part: 100 bytes"] --> F["fragment page: 200 bytes"]
  end
  subgraph after["after skb_linearize(): len 300, data_len 0"]
    L["linear part: 100 + 200 bytes"]
  end
  before -- "skb_copy()" --> after
```

## 2. The problem

`linuxkpi_skb_copy()` (`linux_skbuff.c`, line 248) allocated a buffer of
`(end - head) + data_len` bytes, then:

```c
skb_put(new, skb->len);
memcpy(new->head, skb->data - headroom, headroom + skb->len);
/* then, for each fragment: */
skb_put_data(new, skb_frag_address(frag), frag size);
```

`skb->len` already counts the fragments. So the `memcpy()` read `data_len`
bytes past the linear data (whatever followed in the old buffer), and the
fragments were then appended **again**, after that garbage. The copy was
`len + data_len` bytes long, and it wrote `headroom + headlen + 2 * data_len`
bytes into a buffer of `(end - head) + data_len`: past the end as soon as
`data_len` is larger than the old tailroom.

Who reaches it: mt76 calls `skb_linearize()` on every MCU (firmware) event
(`mt7925/mcu.c`, line 617). An event becomes nonlinear when it spans more than
one RX buffer (`mt76_add_fragment()`, `dma.c`). Before the page pool commit of
the MT7925 series, mt76 got no RX buffers on FreeBSD, so this path was dead.
The bug dates from 349b042b9005 (2022).

A second bug sat in the helper that copy uses for each fragment:

```c
return (page_address(frag->page + frag->offset));
```

`frag->page` is a `struct page *`, so `+ frag->offset` steps `offset`
**struct pages** forward (each entry of the page array describes a
different physical page), not `offset` bytes into the fragment's page.
Any fragment with a nonzero offset was copied from unrelated memory. It came
with 2ab4a4195615 (2025). mt7925 PCI fragments start at offset 0, which is
why the first test case below does not show it.

Measured with the test module, which builds a 100-byte linear part plus a
200-byte fragment (sizes chosen below the tailroom, so the unfixed code
corrupts the data without writing past the buffer), on the ZBook
(2026-12-10), fragment at offset 0:

```
lkpi_skb_linearize_test: before: len 300 data_len 200 nr_frags 1
lkpi_skb_linearize_test: after: len 500 (want 300) data_len 0 nr_frags 1, 200 bytes differ
lkpi_skb_linearize_test: FAIL
```

With the `skb_copy()` fix but not the offset fix, offset 0 passes and a
fragment at offset 512 still fails:

```
lkpi_skb_linearize_test: after: len 300 (want 300) data_len 0 nr_frags 1, 200 bytes differ
lkpi_skb_linearize_test: FAIL
```

## 3. The fix

First commit, in `skbuff.h`:

```diff
-	return (page_address(frag->page + frag->offset));
+	return ((uint8_t *)page_address(frag->page) + frag->offset);
```

Second commit, in `linuxkpi_skb_copy()`:

```diff
 	headroom = skb_headroom(skb);
+	headlen = skb->len - skb->data_len;
 	/* Fixup head and end. */
 	skb_reserve(new, headroom);	/* data and tail move headroom forward. */
-	skb_put(new, skb->len);		/* tail and len get adjusted */
+	skb_put(new, headlen);		/* tail and len get adjusted */
 
-	/* Copy data. */
-	memcpy(new->head, skb->data - headroom, headroom + skb->len);
+	/* Copy the linear part; skb->len also counts the fragments. */
+	memcpy(new->head, skb->data - headroom, headroom + headlen);
```

Copy only the linear part; the existing loop appends the fragments. The copy
is then `headlen + data_len = len` bytes, and the buffer of
`(end - head) + data_len` always holds `headroom + len`.

`headlen` is computed in place because `skb_headlen()` takes a non-const
pointer and `skb_copy()` gets a const one; changing the header would touch
every user of `skb_headlen()`.

Not fixed here: `lkpi___skb_linearize()` clears the fragment entries but
leaves `nr_frags` at its old value (the test prints `nr_frags 1` after
linearizing). The loops in `linux_skbuff.c` skip entries with a NULL page;
the one in `linuxkpi_ieee80211_rx()` (`linux_80211.c`) does not, but mt76
linearizes only MCU events, which never reach that function.

## 4. Tested

ZBook Ultra G1a, 2026-12-10, kernel built from main ab60823017a7 with the
MT7925 series:

| Kernel | Fragment at offset 0 | Fragment at offset 512 | Wi-Fi (iperf3 TX / RX over wlan0) |
|---|---|---|---|
| neither fix | FAIL: len 500, 200 bytes differ (two boots) | not run | 492 / 330 Mbit/s |
| `skb_copy()` fix only | PASS (4 runs, `lkpiskb` 0 in use) | FAIL: 200 bytes differ | 441 / 330 Mbit/s |
| both fixes | PASS | PASS | 513 / 331 Mbit/s |

Not tested: a real MCU event larger than one RX buffer (none seen: an
earlier DTrace run counted 0 calls to `lkpi___skb_linearize()` in 10 scans
and 300 pings), and a fragment larger than the tailroom on the unfixed kernel
(it would write past the buffer).

## Run the test

```sh
cd lkpi_skb_linearize_test
env MAKEOBJDIRPREFIX=/tmp/obj make SYSDIR=/usr/src/sys
sudo kldload ./lkpi_skb_linearize_test.ko   # verdict on the console
sudo kldunload lkpi_skb_linearize_test
```
