# virtual_oss: play a partial block instead of silence

Patch: [0002](virtual_oss_patches/0002-virtual_oss-8-Consume-a-partial-block-instead-of-ski.patch)
of the virtual_oss series (see [virtual_oss.md](virtual_oss.md),
"Upstream status"): the check removed from
`usr.sbin/virtual_oss/virtual_oss/ring.c`, plus a start period for new
streams in `vclient_read_linear()` (see "Stream start" below).

A Windows game run under Wine and streamed by Moonshine crackled through
virtual_oss, and with some buffer sizes it had no sound at all. The
cause is one check in virtual_oss's ring buffer. This page explains it
from the ground up.

## Background

**OSS and `/dev/dsp`.** On FreeBSD a program plays sound by opening
`/dev/dsp` and calling `write(2)` with raw samples. The device keeps a
buffer; a program can ask how much room is left with the
`SNDCTL_DSP_GETOSPACE` ioctl, which returns the fragment size, the
number of fragments and the free bytes.

**virtual_oss.** `virtual_oss(8)` (in base since 2025,
`usr.sbin/virtual_oss`) is a user-space sound server. Through `cuse(3)`
it creates character devices such as `/dev/dsp` and `/dev/dsp.loop`,
mixes what the programs write, and sends the result to the real sound
card and to the loopback device. Moonshine (a game streaming server)
reads the loopback to send the game's sound to the remote player.

**Mixing block.** virtual_oss works in fixed blocks of `-s` length
(here 20 ms). Every block period its main loop (`virtual_oss.c`,
section "(3) Load output samples from all clients") takes one block of
samples from each client and adds them together.

**Ring buffer.** What a client writes is converted to 64-bit internal
samples and stored in `tx_ring[0]`, a ring buffer (`ring.c`). The mixer
takes a block out with `vring_read_linear()`, called through
`vclient_read_linear()` (`virtual_oss.c:82`). A client gets two
fragments of one block each by default (`main.c:392`), so 40 ms of
room at `-s 20ms`.

**Wine's OSS driver.** Wine's `wineoss.drv` (`dlls/wineoss.drv/oss.c`,
`oss_write_data()`) wakes every 10 ms, calls `GETOSPACE`, deduces how
much OSS played since last time, frees that much in the Windows
application's buffer, and writes the new samples. The application (here
an Unreal Engine 5.5 game, through XAudio2) owns a buffer of 1323
frames (30 ms at 44.1 kHz) and adds 441 frames (10 ms) whenever that
much is free. Samples already written to OSS still count as occupied
in the application buffer until OSS reports them played.

## The problem

`vring_read_linear()` before the patch:

```c
	if (total > vring_total_read_len(pvr))
		return (0);
```

If less than one whole block is queued, it reads nothing. The caller
then skips the client: that block is silence for it, and the samples it
did queue stay in the ring. `GETOSPACE` reports free space from what is
in the ring, so the free space does not grow either.

The stuck state measured at `-s 25ms` (frames at the game's 44.1 kHz):

```mermaid
flowchart LR
    A["Game buffer: 1323 frames<br/>1083 occupied, 240 free"] -- "needs 441 free<br/>to add a step" --> A
    W["wineoss<br/>nothing new to write"] -- "GETOSPACE<br/>100 times/s" --> V
    V["virtual_oss ring<br/>1083 frames queued"] -- "needs 1102<br/>for one block" --> V
    V -. "free space never grows" .-> W
    W -. "nothing played, frees nothing" .-> A
```

Each side waits for the other: virtual_oss for a whole block, the game
for a whole step of room, and Wine has nothing to pass between them.

Measured with the game, recording 10 s from `/dev/dsp.loop` and counting
runs of digital silence of 1 ms or more:

| virtual_oss `-s` | Result before the patch |
|---|---|
| 20ms | sound, 93 silent runs, each exactly 20.0 ms (one block) |
| 25ms | no sound |
| 40ms | no sound |
| 15ms | sound, 258 silent runs of 15 ms |

At `-s 25ms`, DTrace on the game's `GETOSPACE` calls showed the
deadlock directly: fragment 8816 bytes (1102 frames), free space stuck
at 8968 bytes, so 1083 frames queued, 19 short of a block, for the
whole run; Wine polled 100 times a second and wrote nothing.

At `-s 20ms` a block is exactly two application steps, so the game can
always reach a whole block, but only just: whenever Wine's write came a
little late, the whole 20 ms block was dropped.

To repeat without the game: `wine_model.py` (below) models Wine and the
game against a private virtual_oss instance with a null backend.

```sh
virtual_oss -S -C 2 -c 2 -r 48000 -b 24 -s 40ms -i 8 -f /dev/null \
    -d vt -l vt.loop -t vt.ctl &
python3 wine_model.py /dev/vt /dev/vt.loop 10
```

## The fix

```diff
-	if (total > vring_total_read_len(pvr))
-		return (0);
-
 	while (total != 0) {
```

`vring_read_linear()` now copies whatever is queued, up to the block,
like its twin `vring_write_linear()` always did for writes. The caller
already handled the rest:

```c
		if (!pvc->profile->synchronized || pvc->sync_wakeup ||
		    total == 0) {
			/* fill rest of buffer with silence, if any */
			if (total_read != 0 && total != 0)
				memset(dst, 0, 8 * total);
			break;
		}
		atomic_wait();
```

Before the patch that padding only ran for synchronized profiles woken
early; now a late client gets its samples played and only the missing
part is silence, as on a real sound card that runs dry. For
synchronized profiles the loop now gathers the block in parts while it
waits instead of in one read; the result is the same block.

Why it is safe: writes into `tx_ring[0]` always move whole internal
frames (`vclient_import_write_locked()`, `dst_mod = channels * 8`), and
the ring size is rounded to a whole frame (`main.c`, "align buffer
size"), so the queued length is always a whole number of frames and a
partial read cannot swap channels. No new memory access: the loop is
bounded by `vring_get_read()`, as before.

**Why this is the root cause, not a workaround.** Two designs in the
code disagree, and the check is the one that is wrong:

- The check came from upstream (github.com/hselasky/virtual_oss)
  commit 4f5e93cc93b3 (2018-09-13, "Use ring buffers instead of block
  buffers"), written inverted (`total < ...`) and corrected the same day
  in 85f11b0c45af ("Fix broken condition"). It carried the old block
  buffers' all-or-nothing behaviour into the rings.
- `vclient_read_linear()` came later, in b31b8e8 (2019-03-07, audio
  master loopback `-L`, submitted by Richard Kralovic). It is written
  for partial reads: it accumulates short reads and pads the rest of the
  block with silence. With the check, `vring_read_linear()` returns 0 or
  the whole block, so `total_read != 0 && total != 0` is never true: the
  padding has been dead code since 2019.
- The kernel's own software mixer behaves like the fixed code:
  `feed_mixer_feed()` (`sys/dev/sound/pcm/feeder_mixer.c`) takes
  whatever a channel has and pads the rest with silence, and a channel
  starts on its first frame (`chn_start()`, threshold `pb->align`), not
  after a block.

The same check has a second symptom: the end of a stream that does not
fill a last block is never played (a 30 ms sound at `-s 20ms` plays
20 ms, see Tested).

**Alternatives.**

- A larger `-s`: makes it worse, see the table; the block must stay
  under the application's buffer minus one step.
- More fragments per client by default (`main.c:392`): does not help
  this case, the limit is the application's 30 ms, not virtual_oss's
  40 ms. Not done.
- Wine reporting the real device period: `wineoss` returns a constant
  10 ms (`def_period`, `oss.c:72`) whatever the OSS fragment size, so
  applications size their buffer for a 10 ms device. Worth fixing in
  Wine too, but every OSS program, not only Wine, benefits from the
  virtual_oss change.
- Game side: `AudioCallbackBufferFrameSize=2048` and
  `AudioNumBuffersToEnqueue=4` in the game's `Engine.ini` (see
  [virtual_oss.md](virtual_oss.md)). Works for that game only.

**What it does not fix.** A client whose buffer is smaller than one
block still cannot fill a block; it now gets its samples plus a short
silence each block instead of nothing. When data stops in the middle
of a block, the padded silence goes through the mixing path and can
come out as -1 (one least significant bit, about -90 dBFS) rather than
exact 0 on the loopback; inaudible.

## Stream start

Removing the check alone has a side effect, found on 2026-12-15. The
all-or-nothing check also kept the start of a stream whole: a client was
not played until it had queued a whole block. With partial reads, a
mixing period that falls between a client's first two `write()` calls
plays the first chunk, then silence.

Measured with `startrace.py` (write 5 ms, pause 15 ms, write 100 ms) at
`-s 20ms`: stock no gap in 8 of 8 runs; check removed only, a 15 ms gap
in 8 of 8 runs. A blocking writer at full speed hit the same race now
and then (3 runs in 45 with a short gap; stock 0 in 20).

The patch therefore gives a client that was idle one mixing period to
queue a whole block before playing what it has; a period with nothing
queued makes it idle again. The start delay is bounded to one period,
where the old check could wait forever (the Wine deadlock). With it:
`startrace.py` no gap at `-s 8ms`, `20ms`, `25ms`, `40ms`; blockwriter 0
gaps in 25 runs; the Wine model clean at all four sizes. The test case
`stream_start_not_split` covers it.

## Tested

Framework laptop, FreeBSD 16.0-CURRENT main-n291187, Realtek ALC623,
wine-proton 11.0.3, Sirens Well (UE 5.5), Moonshine, virtual_oss
built from main d34baf1b5ca0 with and without the patch.

Client model (`wine_model.py`, 10 s, null backend):

| `-s` | before | after |
|---|---|---|
| 20ms | clean | clean |
| 25ms | stalls after start, 99.7 % silent | clean |
| 40ms | no sound | clean |

Burst probe at `-s 40ms` (five 30 ms bursts 200 ms apart): before, 3
blocks of 40 ms played, 30 ms of samples left in the ring; after, five
30 ms bursts at their own times.

The game at `-s 20ms`, no `Engine.ini` workaround, recording
`/dev/dsp.loop` (silence threshold |sample| <= 1 after the patch):

| | silent runs >= 1 ms |
|---|---|
| before, 10 s | 93, 1.86 s silent |
| after, 10 s | 2, of 1 ms each |
| after, 20 s | 0 |

The player reported clean sound after the patch.

Untested: the game at `-s 25ms` and `-s 40ms` with the patch;
synchronized profiles (`virtual_oss_wait`); Bluetooth and sndio
backends; recording (`rx`) paths, which this change does not touch.

Reproduced again on ser6 (FreeBSD 16.0-CURRENT, src 6dc19a71f70c,
2026-12-11), stock and patched virtual_oss built from the same tree,
null backend:

| test | stock | patched |
|---|---|---|
| `wine_model.py`, `-s 20ms` | clean | clean |
| `wine_model.py`, `-s 25ms` | 99.7 % silent | clean |
| `wine_model.py`, `-s 40ms` | no sound | clean |
| `blockwriter.py`, blocking writes of 5 ms, 100 ms, and 10 ms at 44.1 kHz (resampled), `-s 8ms` and `20ms` | clean | clean |
| `tail.py`, one 30 ms write at `-s 20ms` | 19 ms played | 29 ms played |

(`tail.py` counts samples above 1 LSB, so zero crossings take about
1 ms off both results.)

## Files

- The patch: `virtual_oss_patches/0002-*.patch` (the earlier
  `virtual_oss_partial_read.patch`, without the stream start period, is
  replaced by it).
- `wine_model.py`, `ab.sh`: client model and A/B driver, kept in
  `FreeBSD/docs/virtual_oss_partial_read/`.
- `blockwriter.py` (regression check, ordinary blocking writer) and
  `tail.py` (stream tail), `startrace.py` (stream start race),
  `overfill.py` (write() bound) and `filtertail.py` (playback filter
  tail, needs `-G 256 -d vt -G 0`), same directory. Run each against a
  private instance as in `ab.sh`. The regression tests in patch 0001
  cover the same cases without a sound card.
