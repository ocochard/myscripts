# virtual_oss: open the recording device only when a program records

Design proposal for Problem 1 of [virtual_oss.md](virtual_oss.md): with
the default `-f /dev/dspN`, virtual_oss reads the microphone all the time,
which costs about 750 hdac interrupts a second on ser6 (937 instead of
187) whether or not anything records. Status: patch 0006 of the series,
[virtual_oss_patches/](virtual_oss_patches/), branch
`virtual_oss-ondemand` of `~/freebsd-src-voss`; see
[Prototype](#prototype).

Source references are to `usr.sbin/virtual_oss/virtual_oss/` and
`lib/virtual_oss/` in FreeBSD main (6dc19a71f70c), with the patch series
in [virtual_oss_patches/](virtual_oss_patches/) applied.

## Goal

- Same command line and same `/dev/dsp` as today: programs can still
  record from it, nothing to change in `rc.conf`.
- While no program records, the recording device is closed, so the
  codec does not capture and the interrupt rate is the play-only one.
- Starting or stopping a recording does not click or drop playback.

## How the mixer is clocked today

`virtual_oss_process()` (virtual_oss.c) is one loop, one block of `-s`
per turn:

1. `rx_be->transfer()` reads one block from the recording backend.
2. The block is mixed into the recording clients, every playing client
   is mixed into the output, the loopback clients get the output.
3. `tx_be->transfer()` writes the output block, with a jitter check
   before it: output delay 0 => write the block twice
   (`voss_jitter_up`), delay of 3 blocks or more => drop it
   (`voss_jitter_down`).

Step 1 is the clock of the whole server:

| `-R` device | backend | what paces the loop |
|---|---|---|
| `/dev/dspN` (or `-f`) | oss `rec` | `poll()` + `read()` on the card: the card's crystal |
| `/dev/null` | null `rec` | `virtual_oss_wait()`: `usleep()` to the next multiple of the block time on `CLOCK_MONOTONIC` |

With `-f` the input and the output share the card's clock, so the output
buffer stays level by construction. With `-R /dev/null` the loop runs on
the system clock and the card consumes on its own crystal; the jitter
check repeats or drops a block whenever the two drift one block apart.

A recording device can already be changed at run time
(`virtual_oss_cmd /dev/vdsp.ctl -R /dev/null`), but that sets
`voss_dsp_rx_refresh`, which leaves the inner loop and closes and
reopens both devices: playback stops for the reopen, and nothing knows
when to call it.

## Who needs the input

The demand is computed from state that already exists:

| consumer | test |
|---|---|
| client of a `-d` profile that records | `pvc->rx_enabled`, and for a WAV client also `voss_is_recording` (the same test as the mixing code, virtual_oss.c) |
| HTTP stream (`-H`) | its client has `rx_enabled` set at creation (httpd.c), so it counts as a recording client |
| input monitor (`-M i`) | `TAILQ_FIRST(&virtual_monitor_input) != NULL` |
| audio delay locator | `voss_ad_enabled` |
| input peak meter (`virtual_oss_cmd`, httpd) | not a consumer: reads 0 while the device is closed |

`rx_enabled` is 0 when a client opens the device and set by its first
`read()`, `poll(POLLIN)` or `SNDCTL_DSP_SETTRIGGER` with
`PCM_ENABLE_INPUT` (main.c). It is cleared by `SETTRIGGER` without
input, `SNDCTL_DSP_HALT_INPUT` and close. A program that opens `/dev/dsp`
read-write only to play never sets it. Loopback clients (`-l`) are not
consumers: they get the output mix, not the input.

## Proposal

The recording backend gets a third state besides open and closed: the
loop keeps the oss backend loaded but may hold its file descriptor
closed. While it is closed the loop takes its block from the null
`rec` path (silence, paced by `virtual_oss_wait()`), exactly what
`-R /dev/null` does today.

State machine, evaluated once per loop turn under `atomic_lock()`:

```
          demand                    first block ready
 CLOSED ---------> STARTING --------------------------> OPEN
   ^                  |                                  |
   |                  | no demand                        | no demand
   |                  v                                  v
   +------------- (close) <--------- linger expired --- LINGER
                                       demand again => OPEN
```

- **CLOSED**: no recording fd; null clock; zeros fed to the mixing code
  (recording clients see silence, as they do with `-R /dev/null`).
- **STARTING**: the device is opened with the same `open()` as today
  (format, channels, rate, block size), and `read()` is started, but the
  loop keeps the null clock and only takes a block from the device once
  `FIONREAD` reports a whole one. This avoids the gap where the first
  blocking `read()` waits for the codec to fill a block while nothing is
  written to the output.
- **OPEN**: as today: the card's `read()` paces the loop.
- **LINGER**: no consumer left, device still open for a hold time
  (proposed 2 s) so that programs which probe the input (open, read
  once, close: Wine at start-up, browsers asking for a microphone) do
  not make it open and close many times.

Only the recording side changes state: `tx_be` stays open the whole
time and is never reopened, unlike `voss_dsp_rx_refresh`.

`rx_chn`, `rx_fmt` and `buffer_dsp_rx_size` are per open, so they are
recomputed on each STARTING. While closed they take the null backend's
values (`voss_dsp_max_channels` channels); the block is silence, so the
channel count only changes how `format_remix()` spreads zeros.

### Interface

- New option, for example `-A <ms>` (free letters: `A I K T U V W X Y Z
  j n q u v y z`): record on demand, with the linger time. Without it,
  behaviour is unchanged (always open), so nothing changes for existing
  setups until the rc.d default adds it.
- `VIRTUAL_OSS_GET_SYSTEM_INFO` (or a new ctl) reports the state, so
  `virtual_oss_cmd` shows whether the input is open.
- Patch the rc.d default to add the option once it has been run for a
  while.

## Alternatives not taken

| alternative | why not |
|---|---|
| Change the rc.d default to `-R /dev/null -P /dev/dspN` | removes recording from `/dev/dsp`; every program that records (WebRTC, voice chat) breaks silently |
| A script calling `virtual_oss_cmd -R` when a program records | a script cannot see `rx_enabled`; the switch reopens the output too |
| A second instance for recording on another device name | programs open `/dev/dsp` or what the user chose in a mixer; a separate name needs per-program configuration |
| Pace the loop by the output device in every case (blocking write into a bounded buffer) and read the input without blocking | fixes the drift of the null clock too, but changes the clock of every setup, including `-O`/synchronized profiles and Bluetooth; follow-up, after measuring the drift below |

## Risks to measure before writing the code

1. **Drift of the null clock against the card**, while the input is
   closed. This is today's `-R /dev/null` setup; it decides whether the
   CLOSED state needs a playback-paced clock. Measurement below.
2. **Glitch at the switch.** STARTING keeps writing on the null clock,
   so the output should see no gap; the jitter counters before and after
   a start and a stop show it.
3. **Latency of the first recorded data**: one loop turn to see the
   demand, the open, then one codec block. Programs that time their
   first `read()` (Wine's capture start-up) need checking.
4. **`-O` and synchronized profiles**: the null backend does not wait
   when `voss_has_synchronization` is set, the synchronized client paces
   the loop. On demand must keep that path. Measured: works, see
   [With `-O`](#with--o).

### Drift measurement

ser6, 2026-12-15, two extra instances on `hdac1` (`/dev/dsp3`) beside
the system one, `-S -C 2 -c 2 -r 48000 -b 24 -s 8ms -i 8`, no client.
`virtual_oss_cmd` prints `Output jitter: down / up`; the first `up` is
the start of the stream (output buffer empty on the first write).
Script: [virtual_oss_partial_read/drift.sh](virtual_oss_partial_read/drift.sh).

| time | `-R /dev/null -P /dev/dsp3` (null clock) | `-f /dev/dsp3` (card clock) |
|---|---|---|
| 30 s | 0 / 1 | 0 / 1 |
| 150 s | 0 / 1 | 0 / 1 |
| 300 s | 0 / 1 | 0 / 1 |

Then, on the `-f` instance, 3 round trips of
`virtual_oss_cmd /dev/vcard.ctl -R /dev/null` and `-R /dev/dsp3` (5 s
apart): jitter `0 / 7`, so each of the 6 switches emptied the output
once.

- No drift repeat or drop in 5 minutes on the null clock: the CLOSED
  state can use it as is.
- 1 hour, `-A 2000 -f /dev/dsp3`, no recorder (device closed the whole
  time), read every 5 min: output jitter `0 / 1` and 0 playback xruns
  at every read. Script:
  [virtual_oss_partial_read/drift1h.sh](virtual_oss_partial_read/drift1h.sh).
  One machine only: the framework is not measured.
- The existing run-time switch glitches the output on every switch,
  as expected from the reopen of both devices: on demand must not
  reuse `voss_dsp_rx_refresh`, which confirms the STARTING state.

## Tests

kyua cases in `usr.sbin/virtual_oss/tests/virtual_oss_test.c`, with
`snd_dummy` as the card (no sound hardware needed). Whether the
recording device is open is visible from the test as the number of
`/dev/dsp` descriptors virtual_oss holds (`procstat -f` /
`kinfo_getfile(3)` on its pid).

- `record_closed_when_idle`: start with `-f`, no client => one
  descriptor (output only).
- `record_opens_on_read`: a client reads => two descriptors within one
  linger time, and data arrives.
- `record_closes_after_linger`: the client closes => back to one
  descriptor after the linger time.
- `play_only_client_no_record`: a client opened read-write that only
  writes => stays at one descriptor.
- `switch_no_output_gap`: a loopback recorder (as in
  `whole_blocks_played`) records a tone while a second client starts and
  stops reading; no gap in the loopback.

## Prototype

Patch 0006, on top of the series.  It is
simpler than the proposal: no STARTING state.  When something records,
the loop opens the device and its next blocking `read()` starts the
capture (the kernel starts a channel on its first read or poll).  The
measurement below shows that the output does not run dry during that
first read, so STARTING is not needed, at least at `-s 8ms`.

- `virtual_oss.c`: `virtual_oss_rx_wanted()` (the table in [Who needs
  the input](#who-needs-the-input)), the open and close in the loop, and
  silence paced by `virtual_oss_wait()` while closed.  The format switch
  of the loop moves to `virtual_oss_fmt_mask()` so the device can be
  opened again inside the loop.  A failed open is retried every 2 s
  without stopping playback.
- `main.c`, `int.h`, `virtual_oss.8`: option `-A <ms>`, the time
  without a recording client before the device is closed.  Without `-A`
  nothing changes.
- Tests: 5 kyua cases on `snd_dummy` (`record_closed_when_idle`,
  `record_opens_on_read`, `record_closes_when_idle`,
  `play_only_no_record`, `record_switch_no_gap`); 17/17 pass, 4 runs.
  A `-f /dev/dsp5` (dummy) instance holds 2 descriptors on the card, the
  same with `-A 200` holds 1 while idle.

On ser6, a second instance `-s 8ms -A 2000 -f /dev/dsp3`, 3 cycles of a
reader (`dd` from its device for 5 s), script
[virtual_oss_partial_read/ondemand.sh](virtual_oss_partial_read/ondemand.sh):

| moment | descriptors on `/dev/dsp3` | jitter down / up |
|---|---|---|
| idle | 1 (playback) | 0 / 1 |
| reading | 2 | |
| 1 s after the reader left | 2 (idle time not over) | |
| 3 s after the reader left | 1 | 0 / 1 (after each of the 3 cycles) |

6 opens and closes and no output underrun, against one underrun per
switch with `virtual_oss_cmd -R` (0 / 7 above).

### System instance on `-A 2000`

ser6 (Ryzen 7 7735HS), 2026-12-15, machine idle, 60 s per row: the
service stopped and the prototype started with the rc.d default
arguments plus `-A 2000`, then the stock service started again.
Recording is `dd` from `/dev/dsp`. RAPL package energy from MSR
0xc001029b. Script:
[virtual_oss_partial_read/power.sh](virtual_oss_partial_read/power.sh).

| virtual_oss | hdac1 interrupts/s | RAPL |
|---|---|---|
| stock `-f` (service) | 936 | 6.34 W |
| `-A 2000`, idle | 187 | 5.58 W |
| `-A 2000`, a program recording | 937 | 5.92 W |
| `-A 2000`, idle again | 187 | 5.65 W |
| stock `-f` (service again) | 936 | 6.09 W |

- Interrupts: idle falls to the play-only rate (187/s, as `-R /dev/null`
  in [virtual_oss.md](virtual_oss.md)), and recording gives back the
  stock rate. Output jitter stayed `0 / 1` through both switches.
- Power: about 0.6 W less at idle (6.2 W mean of the two stock runs,
  5.6 W with `-A`), the cost of the always-on capture. The two stock
  runs differ by 0.25 W, so that is the precision of one 60 s run. Wall
  power not measured.

### First recorded data

ser6, 2026-12-15, 10 tries per row, client format 32-bit stereo 48 kHz,
250 ms read per try. `block` is a blocking `read()` of 8 ms, `wine`
models wineoss: `O_NONBLOCK`, read what is there every 10 ms. Script:
[virtual_oss_partial_read/firstread.py](virtual_oss_partial_read/firstread.py).

"Silent start" is how long the recording starts with silence. A first
version counted exact zero frames and found none even on a
`-R /dev/null` instance: the mixer dithers recorded samples
(`rx_noise_rem`), so virtual_oss's silence peaks at 256 at 32 bits. The
microphone's noise floor peaks around 10^6, so the script counts frames
under 4096; it reads the whole 256 ms window as silent on `-R /dev/null`.

| device | mode | first data, median / max | silent start, median / max |
|---|---|---|---|
| stock service `-f` | block | 7.9 / 8.2 ms | 0 / 0 ms |
| stock service `-f` | wine | 10.5 / 10.9 ms | 0 / 0 ms |
| `-A 2000`, closed at each open (3 s pause) | block | 7.1 / 7.3 ms | 8 / 8 ms |
| `-A 2000`, closed at each open (3 s pause) | wine | 10.5 / 10.7 ms | 8 / 8 ms |
| `-A 2000`, still open (0.2 s pause) | block | 7.9 / 7.9 ms | 0 / 8 ms |
| `-A 2000`, still open (0.2 s pause) | wine | 10.4 / 10.5 ms | 0 / 0 ms |

- No added latency: the first data comes as fast as with the device
  always open.
- When the device was closed, the first block (8 ms, one `-s`) is
  silence: the client's first read lands in a turn of the loop that is
  already on the closed path, which records silence; the device opens on
  the next turn. To a program this looks like 8 ms of a quiet room.
  The alternative, giving recording clients nothing while closed, would
  delay their first data by one block instead.
- One of the 10 `block` tries with the device still open also started
  with 8 ms of silence; not explained.

### With `-O`

`-O` makes the playback device the master: `voss_has_synchronization`
is set, so the null recording path does not sleep and the loop is paced
by the blocking `write()` to the card. The man page pairs `-O` with
`-R /dev/null`, where `-A` only opens and closes the null backend; the
case where `-A` really opens a card is `-O dev -R dev`, not documented
but accepted.

ser6, 2026-12-15, a second instance per row, 10 s idle then 3 cycles of
reading 1 s from its device (3 s apart, longer than the 2 s idle time).
Underruns are the `xruns` of the instance's playback channel in
`sndctl -f /dev/dsp3 -v` (`sndctl -o -v` prints keys without values on
this CURRENT). Freezing an instance for 0.3 s with `SIGSTOP` gives 321
xruns, so the counter sees underruns. Scripts:
[virtual_oss_partial_read/sync.sh](virtual_oss_partial_read/sync.sh),
`xruns.py`, `rec1s.py`.

| arguments | playback xruns, idle + 3 cycles | 1 s read takes | recorded peak | capture channel idle / reading / 3 s after |
|---|---|---|---|---|
| `-O dsp3 -R /dev/null` | 0 | 0.996 to 1.000 s | 256 (dither) | 0 / 0 / 0 |
| `-A 2000 -O dsp3 -R /dev/null` | 0 | 0.997 to 1.003 s | 256 (dither) | 0 / 0 / 0 |
| `-O dsp3 -R dsp3` | 0 | 0.996 to 0.999 s | 8.1 to 11.1 x 10^6 | 1 / 1 / 1 |
| `-A 2000 -O dsp3 -R dsp3` | 0 | 1.001 to 1.010 s | 6.2 to 14.9 x 10^6 | 0 / 1 / 0 |
| `-A 2000 -f dsp3` | 0 | 0.994 to 1.001 s | 14.6 to 29.8 x 10^6 | 0 / 1 / 0 |

- `-O` works with `-A`: no underrun, recording in real time, and the
  capture channel opens and closes as without `-O`. No need to refuse
  the combination.
- `-L` (a synchronized loopback as master, with `-f /dev/null`) has no
  card to open; the closed path behaves as the null backend it replaces
  (no sleep when a synchronized client exists).

Not measured yet: real Wine capture (the `wine` mode is a model).

### Code review

A review of the first version of 0006 found 3 important issues and 7
nits; 0006 now includes the fixes (17/17 tests, 3 runs; real card cycles
as above).

| finding | verdict | change |
|---|---|---|
| sndio handle closed twice: the outer loop closed the recording backend again after the idle close, and `sndio_close()` keeps the freed handle | confirmed (stock virtual_oss has it too, on a rare path) | close the recording backend only when it is open |
| Drift of the system clock against the card while closed | not seen: 1 h with the device closed, jitter `0 / 1`, 0 xruns (below) | none |
| The open runs in the mixing loop: Bluetooth and sndio opens are slow, and `sndio_open()` calls `errx(1)` on a setup error | confirmed by reading | `-A` applies to OSS and `/dev/null` recording devices only; Bluetooth and sndio stay open |
| A client counts as recording from its first read or input poll until it closes | as designed | documented in the man page |
| The HTTP server keeps the device open | true | documented |
| A muted input monitor keeps the device open | true | none: a configuration choice |
| Failed open warns every 2 s | true | retry delay doubles up to 64 s |
| `-A` parsed with `atoi()` | true | `strtonum()`, 0 to 3600000 ms |
| `record_switch_no_gap` could pass without any switch | true | asserts the device opened during the read and closed after |
| Retry delay kept after a device change | true | reset when the outer loop restarts |

The sndio and Bluetooth backends are ports, not installed on ser6: those
two fixes are from reading the code.

## Plan

1. Done: drift, prototype, switch glitch.
2. Done: system instance on `-A 2000`, interrupts and power.
3. Done: first-read latency (with a model of Wine), `-O`. Still to do:
   real Wine capture.
4. Done: patch 0006.
5. Send the series upstream, then propose the rc.d default change
   separately: it changes behaviour for every user.
