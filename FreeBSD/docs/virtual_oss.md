# virtual_oss: known problems and settings

virtual_oss(8) is the FreeBSD sound server: it opens a sound card and
offers a virtual `/dev/dsp` from userspace (cuse(3)) that several
programs can share, plus optional loopback devices that give back what is
played. FreeBSD base ships it with an rc.d script, `/etc/rc.d/virtual_oss`,
enabled with `virtual_oss_enable="YES"`.

This document gathers the problems found with it on two machines:

- ser6: Beelink SER6, Conexant codec on `hdac1` (`/dev/dsp3`).
- framework (frwk-bsd): Ryzen AI MAX+ 395 (Strix Halo), Realtek ALC623 on
  `hdac1` (`/dev/dsp4`), used as a game streaming host (Moonshine).

Both run FreeBSD 16.0-CURRENT with `hw.snd.latency=2` (the default).

## The default configuration

`/etc/rc.d/virtual_oss` starts one instance, `dsp`, with these arguments
unless `virtual_oss_dsp` is set in rc.conf:

```
-S -C 2 -c 2 -r 48000 -b 24 -s 8ms -i 8 -f /dev/dsp${default_unit}
-d dsp -l dsp.loop -t vdsp.ctl
```

- `-f /dev/dspN` opens the default sound card for playback **and
  recording**.
- `-s 8ms` sets the buffer size.
- `-d dsp` creates `/dev/dsp`; `-l dsp.loop` creates a loopback device
  that returns everything played on `/dev/dsp` (Moonshine and
  [../record-xorg-demo.sh](../record-xorg-demo.sh) record the game sound
  from it).

## Problem 1: the microphone is recorded all the time

Because of `-f`, virtual_oss reads the microphone input permanently, even
when no program records. That recording, not playback, is what keeps the
codec busy.

hdac1 interrupts per second, measured on ser6 with a second virtual_oss
instance (moonlight playing on the same card the whole time):

| virtual_oss arguments | hdac1 interrupts/s |
|---|---|
| none (moonlight alone) | 120 |
| `-s 8ms -f /dev/dsp3` (default) | 937 |
| `-s 8ms -R /dev/null -P /dev/dsp3` (no recording) | 187 |
| `-s 20ms -f /dev/dsp3` | 938 |
| `-s 20ms -R /dev/null -P /dev/dsp3` | 187 |

So recording costs about 750 interrupts a second, and the `-s` buffer
size does not change the interrupt rate (the sound driver's block size,
set by `hw.snd.latency`, does). The framework shows the same 935 to 938
interrupts a second from `hdac1` with the default configuration.

The cost in power on the framework, idle, 60 s, from
[amdxdna_npu.md](amdxdna_npu.md) section 6:

| frwk-bsd, idle | RAPL | Wall |
|---|---|---|
| virtual_oss running (default) | 12.8 W | 24.7 W |
| virtual_oss stopped | 3.97 W | 12.3 W |

That test stopped virtual_oss completely. The share of the recording
alone, measured on ser6 with the prototype of
[virtual_oss_record_on_demand.md](virtual_oss_record_on_demand.md):
about 0.6 W RAPL at idle (6.2 W with `-f`, 5.6 W with the recording
device closed).

Fix: give a playback device only, with `-R /dev/null -P /dev/dspN`
instead of `-f /dev/dspN`. Programs then cannot record from `/dev/dsp`.
A machine that needs the microphone only sometimes can run a second
instance for recording when needed, or stop the service.

## Problem 2: the default buffer is too small (crackling sound under Wine)

A program that does not ask for a buffer size gets two fragments of the
`-s` size from virtual_oss, much less than a kernel sound device gives
(`SNDCTL_DSP_GETOSPACE`, 48 kHz, 16-bit stereo, `hw.snd.latency=2`):

| device | fragments | fragment size | buffer |
|---|---|---|---|
| kernel `/dev/dsp3` (ser6) | 8 | 1024 bytes | 42.7 ms |
| virtual_oss `/dev/dsp`, `-s 8ms` (default) | 2 | 1536 bytes | 16 ms |
| virtual_oss `/dev/dsp`, `-s 20ms` | 2 | 3840 bytes | 40 ms |

Wine's OSS driver (`dlls/wineoss.drv/oss.c`, `oss_write_data()`) writes
every 10 ms and tries to keep three periods (30 ms) queued; it never
sends `SNDCTL_DSP_SETFRAGMENT` and relies on the device's default. That
works on a kernel device (42.7 ms) but not on virtual_oss with its
default arguments (16 ms).

Symptom: Cyberpunk 2077 under wine-proton, streamed by Moonshine, crackled.
Six seconds recorded from `/dev/dsp.loop` on the framework had no clipping,
but 150 runs of exact silence, each 8.0 ms long and exactly 40.0 ms apart:
one virtual_oss block out of five was empty. 40 ms is the common multiple
of virtual_oss's 8 ms block and Wine's 10 ms period.

The timing over one 40 ms cycle, as recorded. Which of the five blocks is
the empty one is drawn for illustration; the recording shows one empty
block every 40 ms, not its position in Wine's cycle.

```mermaid
gantt
    title One 40 ms cycle, Wine writing into virtual_oss
    dateFormat x
    axisFormat %L ms

    section Wine (period 10 ms)
    write 10 ms       :w1, 0, 10
    write 10 ms       :w2, 10, 20
    write 10 ms       :w3, 20, 30
    write 10 ms       :w4, 30, 40

    section -s 8ms (buffer 2 x 8 = 16 ms)
    block 8 ms        :r1, 0, 8
    block 8 ms        :r2, 8, 16
    block 8 ms        :r3, 16, 24
    block 8 ms        :r4, 24, 32
    empty, silence    :crit, r5, 32, 40

    section -s 20ms (buffer 2 x 20 = 40 ms)
    block 20 ms       :s1, 0, 20
    block 20 ms       :s2, 20, 40
```

With `-s 8ms`, Wine wants 30 ms queued but only 16 ms fit, so any delay
on Wine's side leaves an 8 ms block with nothing in it: virtual_oss
plays silence there, which is heard as crackling 25 times a second. With
`-s 20ms`, the 40 ms buffer holds Wine's three periods, and a late write
is absorbed.

A client can ask for more: `SNDCTL_DSP_SETFRAGMENT` with 8 fragments of
2 KB gave 16416 bytes (85 ms) on the default instance.

Fixes:

- `-s 20ms` (40 ms of buffer). It adds about 24 ms of audio delay, which
  does not matter for streaming or games. Verified on the framework with
  the same game: 6 s from `/dev/dsp.loop` had no silent run of 1 ms or
  more (150 before), peak 16383, no clipping.
- FreeBSD base: a larger `-s` in the default arguments of
  `/etc/rc.d/virtual_oss`, so every user gets a buffer close to the
  kernel's.
- virtual_oss itself: `-s` sets both the mixing block and the buffer a
  client gets by default: two blocks, hardcoded in
  `vclient_setup_buffers()` (`usr.sbin/virtual_oss/virtual_oss/main.c`).
  Giving clients more blocks by default was the first idea; it turned out
  not to be needed (next paragraph).

Root cause, found later: the gaps came from the mixer skipping a client
with less than one block queued (see
[virtual_oss_partial_read.md](virtual_oss_partial_read.md)), not from
the buffer size itself. With patch 0002 of the series below, the Wine
client model is clean at the default `-s 8ms` (stock: 235 silent runs,
18.9 % silent, in 10 s; ser6, 2026-12-15). Not yet confirmed with the
real game.

`-s 20ms` is not enough for every game. Sirens Well (UE 5.5) under
wine-proton 11.0.3 still crackled with it: 10 s from `/dev/dsp.loop` had
93 silent runs, each exactly 20 ms (one whole block), at irregular
times, no clipping (peak -12 dBFS), with the CPU mostly idle.

A larger block is not the fix: with `-s 25ms` or `-s 40ms` the game went
completely silent. ktrace showed Wine calling `SNDCTL_DSP_GETOSPACE` 100
times a second and almost never writing. DTrace on the returned
`audio_buf_info` at `-s 25ms` (stream at 44.1 kHz, 8 bytes per frame):
fragsize 8816 bytes (1102 frames), fragstotal 2, free space stuck at
8968 bytes, so 1083 frames queued, just under one block, which
virtual_oss does not consume. The game's mmdevapi buffer is 1323 frames
(30 ms) and it adds 441 frames (10 ms) at a time: with 1083 frames
held, only 240 are free, so it cannot add a step either. Deadlock.

The block must therefore be at most the application buffer minus one
application step, 2 x 10 ms here. At exactly 20 ms there is sound but
no slack (the gaps above). Smaller is not better either: `-s 15ms` gave
258 silent runs of 15 ms in 10 s, at a regular rhythm. More fragments
per client would not help, since what Wine has queued (`held_frames`)
can never exceed the application's own buffer.

Fix on the game side: an Unreal Engine game's audio buffer is set by
the user config, in the prefix at
`users/steamuser/AppData/Local/<Game>/Saved/Config/Windows/Engine.ini`:

```ini
[/Script/WindowsTargetPlatform.WindowsTargetSettings]
AudioCallbackBufferFrameSize=2048
AudioNumBuffersToEnqueue=4
```

With it and `-s 20ms` unchanged, 10 s from `/dev/dsp.loop` had one
silent run of 1 ms or more (93 before), and the sound was clean.

Root cause and fix in virtual_oss itself: a client short of one block
got a whole block of silence and its samples stayed unread, see
[virtual_oss_partial_read.md](virtual_oss_partial_read.md). With that
patch the game is clean at `-s 20ms` without the `Engine.ini` change.

Not chosen: making Wine request its buffer with `SNDCTL_DSP_SETFRAGMENT`.
Wine's assumption holds on kernel devices; the problem is virtual_oss's
small default, which any program that relies on the default would hit.

## Problem 3: Wine does not find virtual_oss's /dev/dsp

wineoss builds its device list from the kernel (`SNDCTL_SYSINFO` and
`SNDCTL_AUDIOINFO`). `/dev/dsp` from virtual_oss is a userspace device, so
it is not in that list, and wineoss falls back to the first kernel device
(on the framework `/dev/dsp0`, an HDMI output): the game's sound bypassed
virtual_oss and never reached the stream.

Root cause: the list is incomplete, not Wine's logic. Wine opens
`/dev/dsp`, asks its devnode with `SNDCTL_ENGINEINFO` (virtual_oss
answers `/dev/dsp`) and looks it up in the list it built from
`/dev/mixer`. The kernel builds that list in `dsp_oss_audioinfo()`
(`sys/dev/sound/pcm/dsp.c`) from kernel sound cards only, although it
already holds the userspace devices registered through sndstat, with
devnode, rates, formats and channels (`sndstat.c`, `struct
sndstat_userdev`; `cat /dev/sndstat` shows them under "Installed devices
from userspace"). virtual_oss cannot fix this: programs query the
kernel's `/dev/mixer`, not virtual_oss.

Worked around by a Wine patch that adds the default device when it is
missing from the list: commit `e09a9985bb9` "wineoss.drv: Add a default device that is
not a kernel device." in `~/wine` (branch
`wineoss-userspace-default-device`), and the same change in the
wine-proton port (`files/patch-dlls_wineoss.drv_oss.c`, PORTREVISION 6).
[../wine-game.sh](../wine-game.sh) then points Wine's default output at
`/dev/dsp` when a streaming server sets `AUDIODEV`.

The port patch is not upstream. On 2026-11-29 the update to wine-proton
11.0.3 from the builder (bigone, `builder-default`) replaced the patched
package and the games were silent again. The hunk was merged into the
existing `patch-dlls_wineoss.drv_oss.c` of bigone's `default` ports tree
(PORTREVISION 1, `wine-proton-11.0.3_1`); check it is still there after
each wine-proton update. Symptom in a `WINEDEBUG=+oss,+mmdevapi` trace:
`Unable to find device L"{0.0.0.00000000}.{...}"` followed by
`oss_create_stream devnode: /dev/dsp0`; `fstat | grep dsp` shows the game
writing to `dsp0` instead of `dsp`.

## Problem 4: write() queues three times the advertised buffer

`SNDCTL_DSP_GETOSPACE` reports the buffer as two blocks, and as full
once they are queued, but `write()` keeps accepting data. A client's
data goes through two rings (`vclient_setup_buffers()` in
`usr.sbin/virtual_oss/virtual_oss/main.c`):

- `tx_ring[1]`, the client's format, the advertised size (2 blocks);
- `tx_ring[0]`, the mixer's 64-bit format, twice that size ("allow for
  jitter"), so 4 blocks.

`vclient_write_oss()` blocks only when `tx_ring[1]` is full, and it
first moves `tx_ring[1]` into `tx_ring[0]` each time, so a writer can
queue 2 + 4 = 6 blocks. The kernel device accepts exactly what it
advertises.

Measured on ser6 on 2026-12-14 with
[virtual_oss_partial_read/overfill.py](virtual_oss_partial_read/overfill.py)
(non-blocking writes of silence until `EAGAIN`, private instance, null
backend), stock and partial-read builds alike:

| device | advertised | accepted | GETODELAY after |
|---|---|---|---|
| virtual_oss `-s 8ms`, 48 kHz | 3072 B (16 ms) | 9216 B (48 ms) | 46.7 ms |
| virtual_oss `-s 20ms`, 48 kHz | 7680 B (40 ms) | 23040 B (120 ms) | 118.8 ms |
| virtual_oss `-s 20ms`, 44.1 kHz | 7056 B (40 ms) | 21264 B (120.5 ms) | 117.5 ms |
| kernel `/dev/dsp3`, 48 kHz | 8192 B (42.7 ms) | 8192 B (42.7 ms) | 42.7 ms |

Effects: a program that fills the device with blocking writes runs
three times the latency it was told (120 ms instead of 40 ms at
`-s 20ms`), and `SNDCTL_DSP_GETODELAY` returns more than
`fragstotal * fragsize`, which OSS programs do not expect. Programs that
size their writes from `GETOSPACE`, as Wine does, are not affected.

Fixed by patch 0003 of the series below: `write()` now limits each copy
to the free space computed as `GETOSPACE` and `poll()` do (both rings).
Blocking writers of 5 ms to 100 ms chunks, at 48 kHz and resampled from
44.1 kHz, played without a gap in 30 runs at `-s 20ms`.

## Recommended settings

Streaming host (framework), in `/etc/rc.conf`:

```sh
# virtual_oss for Moonshine: no microphone capture (-R /dev/null), 20 ms
# buffer (Wine needs more than the default 2 x 8 ms)
virtual_oss_dsp="-S -C 2 -c 2 -r 48000 -b 24 -s 20ms -i 8 -R /dev/null -P /dev/dsp4 -d dsp -l dsp.loop -t vdsp.ctl"
```

`-P` names the card explicitly, where the default arguments use
`hw.snd.default_unit`.

Applied on the framework on 2026-11-20: `hdac1` went from 937 to 187
interrupts a second, a client gets 40 ms of buffer, and Cyberpunk 2077
streamed by Moonshine has no more gaps.

`-s 20ms` alone is not enough for games whose audio buffer is close to
one block (Sirens Well, Problem 2): those also need the virtual_oss
patch from [virtual_oss_partial_read.md](virtual_oss_partial_read.md),
or a larger buffer in the game's own config. Do not raise `-s` above
20 ms for Wine games without the patch: at 25 ms and more they go
silent.

Without any sound card (no local sound, no hdac interrupts at all),
virtual_oss can run with `-f /dev/null` and a loopback master device
(`-L`); not tested here.

## Upstream status

The virtual_oss fixes form one series on FreeBSD main, in
[virtual_oss_patches/](virtual_oss_patches/) (`git format-patch`,
branch `virtual_oss-series` in the worktree `~/freebsd-src-voss` on
ser6). Patch 0001 adds the first virtual_oss regression tests, with
each bug below as an expected failure; each fix removes its test's
expected failure. Every commit of the series builds and passes the
suite (expected failures 5, 3, 2, 1, 0). Patch 0006 is a feature, not a
bug fix: its 5 new cases pass with it (17/17).

| # | Bug | Patch | Test case | Status |
|---|---|---|---|---|
| 0001 | No virtual_oss tests at all | [0001](virtual_oss_patches/0001-virtual_oss-8-Add-regression-tests.patch) | 12 cases, ATF C | ready, not submitted |
| 0002 | Mixer skips a client short of one block: one-block gaps, Wine deadlock, stream tail never played (Problems 2 and the partial read) | [0002](virtual_oss_patches/0002-virtual_oss-8-Consume-a-partial-block-instead-of-ski.patch) | `partial_block_played`, `underrun_frees_buffer`, `stream_start_not_split` | ready, not submitted |
| 0003 | `write()` accepts 3 times the reported buffer (Problem 4) | [0003](virtual_oss_patches/0003-virtual_oss-8-Do-not-queue-more-than-the-reported-bu.patch) | `nonblock_write_bounded` | ready, not submitted |
| 0004 | `SNDCTL_AUDIOINFO` ignores `ai.dev` | [0004](virtual_oss_patches/0004-virtual_oss-8-Reject-device-numbers-SNDCTL_SYSINFO-d.patch) | `audioinfo_dev_range` | ready, not submitted |
| 0005 | Playback filter (`-G`) stops with the data: its last samples are lost or played late | [0005](virtual_oss_patches/0005-virtual_oss-8-Keep-the-playback-filter-running-to-th.patch) | `filter_keeps_samples` | ready, not submitted |
| 0006 | Microphone recorded all the time (Problem 1): new `-A <ms>` opens the recording device only while something records, design and measurements in [virtual_oss_record_on_demand.md](virtual_oss_record_on_demand.md) | [0006](virtual_oss_patches/0006-virtual_oss-8-Open-the-recording-device-only-while-s.patch) | `record_closed_when_idle`, `record_opens_on_read`, `record_closes_when_idle`, `play_only_no_record`, `record_switch_no_gap` (on `snd_dummy`) | ready, not submitted; real Wine capture not tested |

To apply and test on a FreeBSD main tree (needs `cuse` and `snd_dummy`
loaded, run as root):

```sh
git am virtual_oss_patches/*.patch
make -C usr.sbin/virtual_oss all install
make -C usr.sbin/virtual_oss/tests all install
kyua test -k /usr/tests/usr.sbin/virtual_oss/Kyuafile
```

Not in the series:

| Fix | Where | Status |
|---|---|---|
| Add `-A 2000` to the rc.d default arguments (Problem 1) | `libexec/rc/rc.d/virtual_oss` | not written: after 0006 is accepted, separately, it changes behaviour for every user |
| Larger default client buffer, larger default `-s` | virtual_oss, rc.d | dropped: 0002 removes the gaps at `-s 8ms` in the model |
| `SNDCTL_SYSINFO`/`SNDCTL_AUDIOINFO` list the userspace devices sndstat already knows (Problem 3 root cause) | FreeBSD src, `sys/dev/sound/pcm/dsp.c` | not written; device numbering to agree with the sound maintainer first |
| Optional safety net: wineoss lists the default device when it is not a kernel device | Wine, `dlls/wineoss.drv/oss.c` | commit `e09a9985bb9` in `~/wine`, not submitted; not needed once the kernel lists userspace devices |
| Same, wine-proton port | FreeBSD ports, `emulators/wine-proton` | local port patch only, keep until the kernel fix ships |
| Low priority: wineoss reports a constant 10 ms period (`def_period`) | Wine, `dlls/wineoss.drv/oss.c` | not written; causes none of the bugs seen |

## Not done

- Measure the wall power of the playback-only configuration: RAPL is
  measured (5.6 W against 6.2 W with recording, see
  [virtual_oss_record_on_demand.md](virtual_oss_record_on_demand.md)),
  the wall is not.
