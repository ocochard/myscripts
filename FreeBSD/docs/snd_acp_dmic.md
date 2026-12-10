# snd_acp: recording from the built-in microphones of AMD laptops

Patch: [snd_acp_dmic.patch](snd_acp_dmic.patch), three commits on FreeBSD
main 74d47d9e98e1, in review as
[#124](https://ron-dev.freebsd.org/FreeBSD/src/pulls/124):

| Commit | Subject |
|---|---|
| 6c42b5d771b1 | snd_acp: Add a driver for AMD ACP digital microphones |
| 01166de58bbf | snd_acp: Mute the start burst and remove the DC offset |
| 6ab1a79fe8cf | snd_acp: Set the microphone gain with the recording level |

The capture part, `acp-pdm.c`, is Vladimir Kondratyev's (wulf) driver
from [#136](https://ron-dev.freebsd.org/FreeBSD/src/pulls/136), written
for ACP 6.x, with the fixes of section 3. The PCI part, `acp.c`, merges
his ACP 6.x and 6.3 drivers from #136 with the ACP 7.x one into a single
driver. The first commit carries his `Co-authored-by:`.

Machines: an HP ZBook Ultra G1a laptop (AMD Ryzen AI Max+ PRO 395,
Strix Halo, ACP revision 0x70, two digital microphones), and two
machines without microphones for the other generations: a Ryzen 7
7735HS mini PC (revision 0x60) and a Ryzen 7 8845HS server (revision
0x63). Line numbers below are `sys/dev/sound/pci/acp/acp.c` and
`acp-pdm.c` in 6ab1a79fe8cf. Raw data from Linux: [acp/](acp/).

## 1. Background

**Digital microphones (DMIC) and PDM.** A laptop microphone does not
send numbers like a sound card does. Each digital microphone sends one
bit per clock tick, at a few MHz: a 1 when the air pressure goes up, a 0
when it goes down. This is *pulse density modulation* (PDM): the density
of 1s follows the sound. Something must count those bits over a short
window to get ordinary samples (32-bit numbers at 48 kHz here); that
step is called *decimation*.

**The Audio Coprocessor (ACP).** On recent AMD processors the PDM
microphones are not wired to the HDA codec (the Realtek ALC245 that
drives the headphone jack) but to a separate block, the ACP, PCI device
1022:15e2. The ACP contains a DSP, I2S and SoundWire links, and the PDM
receiver. This driver uses only the PDM receiver and the ACP's DMA
engine. The other three parts:

- **DSP** (digital signal processor): a small programmable audio
  processor, a Tensilica Xtensa core. Linux drives it with Sound Open
  Firmware (SOF, modules `snd_sof_amd_acp70` and `snd_sof_xtensa_dsp`;
  loaded on Ubuntu but unused on the laptop, which takes the plain
  path). With its firmware it processes audio without waking the CPU:
  noise suppression and echo cancellation on the microphones, and wake
  on voice (listening for a keyword during sleep; that is what the ACPI
  method `_WOV` describes). Without it the microphones deliver their raw
  signal, and any processing runs on the CPU, in user space.
- **I2S** (Inter-IC Sound): a simple serial bus that carries audio
  samples between chips. On other designs the ACP's I2S ports connect
  an external codec, amplifiers, or the Bluetooth call audio. The
  laptop's speakers and jack use the HDA codec and the CS35L54
  amplifiers on I2C instead.
- **SoundWire**: a newer two-wire digital audio bus from the MIPI
  Alliance, which carries audio and control together. ACP 6.3 and 7.x
  have SoundWire controllers (Linux module `soundwire_amd`, loaded on
  Ubuntu, nothing attached on the laptop).

None of the three is needed to record; the DSP's processing and wake on
voice are the only features missing. Wake on voice is only useful once
the laptop reaches deep sleep (S0i3), which FreeBSD does not do yet
there, and noise suppression can run in user space. The DSP would need
AMD's signed SOF firmware, the SOF message protocol and topology files:
a much larger driver.

**ACP generations.** Every ACP since Raven has the PCI ID 1022:15e2; the
PCI revision tells the generation. This driver supports three, the ones
Linux drives with a PDM path:

| Generation | Revisions | Processors | Linux driver |
|---|---|---|---|
| ACP 6.x | 0x60, 0x6f | Ryzen 6000 and 7035 (Rembrandt) | `sound/soc/amd/yc` |
| ACP 6.3 | 0x63 | Ryzen 7040 and 8040 (Phoenix, Hawk Point) | `sound/soc/amd/ps` |
| ACP 7.x | 0x70 to 0x72 | Ryzen AI Max (Strix Halo) | `sound/soc/amd/ps` |

The PDM receiver and its DMA have the same registers on all three. What
differs is a few writes at power-up and power-down, which pin
configurations route the PDM interface, and how the firmware says that
microphones are wired.

**One PCI driver, one capture driver.** The work is split in two
drivers in one module, `snd_acp.ko`, joined by the structure
`acp_pdm_pcminfo` in `acp.h`:

```mermaid
flowchart TB
  PCI["pci3"] --> ACP["acp0 (acp.c)<br>generation table, power, reset,<br>interrupt, microphone detection"]
  ACP -- "child device + acp_pdm_pcminfo<br>(registers, ih callback, DMA tag)" --> PCM["pcm6 (acp-pdm.c)<br>channel, DMA ring, mixer"]
  PCM --> DSP["/dev/dsp6, /dev/mixer6"]
```

The parent owns the PCI function: it maps the registers, powers the
ACP on, owns the interrupt and creates the `pcm` child. The child is an
ordinary `pcm(4)` driver that uses the parent's registers through the
shared structure; the parent's interrupt handler calls the child's
`ih` callback on each PDM block (`acp_intr()`, line 271).

**DMA through a page table.** The ACP does not write to system memory
by address directly. It writes to its own address space; an *address
translation unit* (ATU) maps those addresses to system pages through a
small page table that the driver fills, one entry per 4 KB page
(`acp_pdm_start()`, line 119):

```mermaid
flowchart LR
  MIC[2 digital microphones] -- PDM bits --> PDM[ACP PDM receiver<br>decimation]
  PDM -- 32-bit samples --> DMA[ACP DMA<br>ring at ACP address 0x04000000]
  DMA -- ATU + page table<br>16 entries at 0x10000 --> RAM[64 KB ring<br>in system memory]
  DMA -- every block --> IRQ[MSI<br>ACP_EXTERNAL_INTR_STAT bit 16]
  IRQ --> PCM["pcm(4): chn_intr()"]
  RAM --> PROC["acp_pdm_rec_process()<br>mute first 100 ms<br>DC high-pass"]
  PROC --> PCM
  PCM --> DSP[/dev/dsp6/]
```

**DMA tags and the IOMMU.** A driver allocates DMA memory through a
`bus_dma` *tag*, which it asks from its parent bus with
`bus_get_dma_tag()`. The tag decides which address the device is given
for a buffer. With an IOMMU translating DMA (`hw.iommu.dma=1`), each
PCI device has its own I/O page table, and a buffer is usable only if
it was mapped through that device's tag; any other address faults.
pci(4) hands the IOMMU tag only to its direct children
(`pci_get_dma_tag()` in `sys/dev/pci/pci.c`). The `pcm` child is a
grandchild of pci, and the ACP does its DMA, so the ACP must give its
child its own tag.

**pcm(4) drivers.** FreeBSD's sound system does the format and rate
conversion, mixing and the `/dev/dsp` interface. A hardware driver gives
it channels: methods to set format and block size, start and stop
(`trigger`), and report the position in the ring (`getptr`). It calls
`chn_intr()` each time a block is ready (`acp_pdm_intr()`, line 168).

**Locks.** pcm(4) calls `trigger` and `getptr` with the channel lock
held, and `chn_intr()` takes that lock itself. The mixer runs under the
device lock, and when the device goes away `pcm_unregister()` frees the
channel *before* `mixer_uninit()` sets every mixer control one last
time. So the capture driver keeps its own small lock for its state:
taken inside the channel lock, never held across `chn_intr()`, and
alive after the channel is gone.

**Power and reset.** Before use, the ACP is powered on through its
power-gating state machine (`ACP_PGFSM_CONTROL`/`STATUS`) and reset
(`ACP_SOFT_RESET`) (`acp_init()`, line 314; `acp_reset()`, line 298).

**DC offset and high-pass filter.** A recording is a list of numbers
that swing around zero. When the microphone's zero point is off, every
sample carries the same constant on top of the sound: a *DC offset*
(DC as in direct current, a level that does not change). It cannot be
heard, but it eats headroom (the signal clips sooner on one side),
fools level meters and voice detectors, and clicks when a recording
starts or stops. A *high-pass filter* lets fast changes through and
blocks slow ones; a constant is the slowest change there is (0 Hz). The
simplest one keeps a running average of the signal and subtracts it:

```
mean = mean + (x - mean) / 1024     /* follows slow changes only */
y    = x - mean                     /* what is left: the sound */
```

The average follows changes slower than about 7.5 Hz at 48 kHz
(48000 / 1024 / 2 pi); speech (100 Hz and up) passes unchanged. The
kernel does not use floating point, so `mean` is kept multiplied by
1024 in a 64-bit integer and the division is a shift
(`ACP_PDM_DC_SHIFT`, line 49).

**How a driver module gets loaded and unloaded.** At boot,
`devmatch(8)` lists the devices that have no driver and loads the
modules that declare their IDs with `MODULE_PNP_INFO` (`kldxref(8)`
collects these declarations in `linker.hints`). `snd_acp.ko` declares
1022:15e2. One module file can register several drivers, one per
`DRIVER_MODULE()`; `kldunload` removes them in the reverse order of
their registration (`module_register_init()` in
`sys/kern/kern_module.c` moves each one to the head of the file's
list).

## 2. The problem

FreeBSD has no driver for the ACP, so the built-in microphones are
invisible:

```
$ pciconf -l pci0:195:0:5
none0@pci0:195:0:5: class=0x048000 rev=0x70 ... vendor=0x1022 device=0x15e2
$ cat /dev/sndstat
pcm4: <Realtek ALC245 (Analog)> (play/rec) default
...
```

`pcm4` records only from the headset jack: the codec's pin
configuration (`dev.hdaa.1.nid*_config`) has one microphone pin, nid 25,
"Mic, Jack, Left", and no internal one.

Once a driver records, two flaws show in the samples (raw recordings
saved and analysed afterwards, filter off):

- Every recording starts with a burst of noise at full scale (peak 0
  dBFS) that lasts about 60 ms; then the level of channel 0 drifts for
  300 to 500 ms before it settles. This is the click at the start of
  each recording.
- After that, channel 0 carries a DC offset of -22 to -24 dBFS (Linux
  on the same laptop: -22.9), channel 1 a much smaller one. wulf sees
  an offset on Lenovo ThinkBooks (ACP 6.x) too, the same on every model
  he tried, and the clicks it causes at start and stop.

On Ubuntu the microphones work, through Linux's `snd_acp_pci` and its
`acp-pdm-mach` card: 2 channels, 32-bit, 48 kHz. A register trace of
Linux (mmiotrace, [acp/mmiotrace-summary.txt](acp/mmiotrace-summary.txt))
shows the sequence: power on and reset at probe; for a capture, the ATU
and its page table, the PDM clock, decimation and ring, then enable;
one interrupt per 8 KB.

wulf's drivers from #136, tried on the laptop with the ACP 6.3 probe
extended to revision 0x70, recorded at the right rate, so the PDM block
is the same. They also have nine problems, which this patch fixes:

| # | Problem in #136 | Measured or read |
|---|---|---|
| 1 | `mixer_init()` after `pcm_register()`: no `/dev/mixer6`, since `pcm_register()` creates the mixer device only when the mixer exists | measured: no `/dev/mixer6` |
| 2 | the interrupt held the channel lock and `chn_intr()` took it again | read: panics on an INVARIANTS kernel |
| 3 | a recording across suspend and resume stopped: the reset cleared the PDM and DMA enables and resume did not set them again | measured: `read` returns EAGAIN |
| 4 | pcm(4) picked 512-byte blocks | measured: 750 interrupts/s |
| 5 | `getptr` subtracted the start count only once bytes had arrived; the 64-bit counter was read in two halves without a retry | read |
| 6 | `kldunload` panicked: the mixer callback took the lock of the channel `pcm_unregister()` had just freed | measured: page fault in `__mtx_lock_sleep()`, backtrace `acp_pdm_mixer_set` < `mixer_set` < `mixer_uninit` < `pcm_unregister` |
| 7 | ACP 6.x read `AcpDmicConnected` from the ACPI node of the PCI bus (`device_get_parent(dev)`); Linux reads the ACP's own node | read |
| 8 | ACP 6.x compared its laptop list with `strcmp()`; Linux's `DMI_MATCH` is a substring match, so `{ "LENOVO", "21D2" }` never matched a longer product name | read |
| 9 | the four `kern_getenv()` strings of that comparison were never freed | read |

## 3. The fix

**acp.c, the PCI driver** (first commit). One driver serves the three
generations; a table, `struct acp_gen` (line 64), holds what differs,
taken from Linux's `yc/` and `ps/` drivers:

| | ACP 6.x (line 76) | ACP 6.3 (line 86) | ACP 7.x (line 97) |
|---|---|---|---|
| Power-on write to `ACP_PGFSM_CONTROL` | 0x01 | 0x01 | 0x1F |
| State bits of `ACP_PGFSM_STATUS`; state that needs no write | 0x03; 1 (power-on in progress) | 0x03; 1 | 0xFF; 0 |
| Pin configurations routing PDM | 4-8, 10-14 | 4-8, 10-14 | 4-8, 10-14, 17-20 |
| `ACP_CLKMUX_SEL` 3 at init, 0 at deinit | yes | no | no |
| `ACP_ZSC_DSP_CTRL` 0 at init, 1 at deinit | no | yes | yes |
| `ACP_CONTROL` 0 at deinit | yes | yes | no |
| Microphones reported by | `AcpDmicConnected` on the ACP, or the laptop list | the DMIC node | the DMIC node |

- Probe (`acp_lookup()`, line 497): PCI 1022:15e2 and one of the
  revisions above. devmatch(8) loads the module on any Ryzen machine
  with an ACP; probe then refuses the other revisions. One
  `pci_device_table` serves the match and `PCI_PNP_INFO()`; the
  revision check stays in code because pci(4) gives devmatch no
  `revid`.
- Attach (line 543): map BAR 0 and check it covers the highest register
  the drivers touch (the last page table entry, 0x10080; the BAR is 256
  KB). Power on, `ACP_CONTROL` 1, reset, then the clock mux or DSP
  control write of the generation. Each power and reset poll gives up
  after 2 ms (400 polls of 5 us), the longest Linux bound (7.x); on
  all three test machines the ACP was already powered and the reset
  completed at the first read.
- Microphone check (`acp_has_dmic()`, line 466), as Linux: the pin
  configuration routes the PDM interface, and `_WOV` of the ACP, when
  present, is not 0. On 6.3 and 7.x, the ACPI node at address 2 below
  the ACP has the `_DSD` property `acp-audio-device-type` 2
  (`acp_get_dsd_int()`, line 365, finds the device-properties UUID
  anywhere in `_DSD`). On 6.x, the ACP's own `AcpDmicConnected`
  property is 1 while `_WOV` is present, or the machine is in
  `acp6x_dmi[]` (line 128), a list of laptops whose firmware does not
  report its microphones, matched by substring on the SMBIOS strings
  (`acp6x_dmi_match()`, line 432). Without microphones the attach fails
  and resets the ACP. Then MSI (or a shared INTx), and the `pcm` child.
- Interrupt (line 271): only the PDM source is enabled, so the handler
  reads and acknowledges bit 16 of `ACP_EXTERNAL_INTR_STAT`, then calls
  the child.
- DMA tag (`acp_get_dma_tag()`, line 648): the child gets the ACP's own
  tag, as `hdac_get_dma_tag()` does for HDA streams, so with the IOMMU
  on its ring is mapped in the ACP's I/O page table.
- Detach (line 602): remove the interrupt handler first, mark it gone
  (`intr_gone`), then detach the child, deinit and release. The child
  refuses to detach on its own (`devctl detach pcm6` gets EBUSY):
  otherwise a handler already running could reach the freed channel.
  The PCI driver is registered with `DRIVER_MODULE_ORDERED(...,
  SI_ORDER_ANY)` (line 673), after the child's driver, so `kldunload`
  removes it first and its detach runs before the child's, as
  `snd_hda` does since d4bfebf917bc.
- Suspend and resume: the child stops (and remembers to restart), the
  ACP is reset; on resume the ACP is powered up again before the child
  restarts.

**acp-pdm.c, the capture driver** (first commit, wulf's structure and
register sequence, with the fixes):

- Its own lock (`scp->lock`) for its state: problems 2 and 6.
  `acp_pdm_intr()` reads `run` under it and calls `chn_intr()` after
  releasing it.
- Mixer created before `pcm_register()`: problem 1.
- Start (`acp_pdm_start()`, line 119): page table for the 64 KB ring (a
  contiguous buffer below 4 GB), ATU, PDM interrupt, 2 channels,
  decimation, PDM clock, gain, ring address, size and interrupt
  watermark (the block size), then PDM and DMA enable, and wait for the
  DMA's running bit. If it does not start, the driver stops it and
  `trigger` returns EIO.
- Stop (line 101) clears the DMA enable whenever it is set, also after a
  start that timed out, so no late DMA writes into a freed ring.
- Blocks are powers of two from 4 KB to 32 KB, the ring stays 64 KB:
  problem 4.
- Position (`acp_pdm_chan_getptr()`, line 366): the ACP counts the bytes
  it wrote in a 64-bit counter that goes on across recordings
  (`acp_pdm_get_byte_count()`, line 78, re-reads until the high half is
  stable); start saves it, getptr returns the difference modulo the
  ring, rounded down to an 8-byte frame: problem 5.
- Suspend stops the DMA and remembers it ran; resume zeroes the ring
  and starts again: problem 3. The DMA restarts at offset 0 while
  pcm(4) keeps its read pointer, so what it reads before catching up
  is silence, not old audio. A stop that arrives while suspended (an
  application closing the device after `devctl suspend`) clears the
  restart flag (`acp_pdm_chan_trigger()`, line 291), so resume does not
  start a DMA nobody reads.
- Detach stops the DMA, then `pcm_unregister()`.

Problems 7 to 9 are fixed in `acp_has_dmic()` and `acp6x_dmi_match()`
above.

**Cleaning** (`acp_pdm_rec_process()`, line 319, second commit):
`pcm(4)` calls `getptr` before it reads the ring, so the driver
processes the samples that arrived since the last call in place, and
only then reports them. It writes zeros over the first 100 ms
(`ACP_PDM_MUTE_BYTES`, line 50), starts the running average of each
channel from the first sample it keeps (also after an overrun or a
mute), and subtracts it (the filter above, saturated to 32 bits). It
tracks its progress in bytes since the start, not as a ring offset, so
the mute window survives the ring wrapping. The filter is skipped when
`dev.pcm.N.bitperfect` is set, the standard sound(4) switch for
unprocessed samples; the mute stays, since the burst is not sound.

**Gain** (`acp_pdm_mixer_set()`, line 195, third commit): bits 4:3 of
`ACP_WOV_MISC_CTRL` (0x2c5c) are a 2-bit PDM gain, 0 to 3, each step 6
dB (measured, section 4). Linux's PS PDM driver sets it from its
`pdm_gain` module parameter, default 3, with no mixer control. Here the
mixer's recording level (`rec`) sets it: 1-24 is gain 0, then one step
per 25; `mixer.c` gives `rec` 75 at attach, which keeps gain 3. A
change applies at once, also during a recording, and the DC estimate is
scaled with it so the filter stays settled. Level 0 (what mixer(8) sets
to mute `rec`) zeroes the samples, `bitperfect` included: the lowest
gain is only 18 dB down and still records.

Where the values come from: there is no public datasheet. Register
offsets and sequences follow Linux's `sound/soc/amd/yc` (6.x) and
`sound/soc/amd/ps` (6.3, 7.x) drivers; the register trace of Linux on
the laptop confirms the order for 7.x. No Linux code is copied (those
files are GPL); the register names are those of #136. The laptop list
is data taken from Linux's `yc_acp_quirk_table`: wulf's copy has 133
entries, and the 110 of the Linux tree of July 2026 used here are all in
it.

Alternatives:

- One PCI driver per generation, as #136 has (`acp6x.c`, `acp63.c`, and
  one for 7.x): three near-copies of the same power, reset and
  interrupt code. christos asked for one driver with a table.
- A separate module for the capture driver (`snd_acp_pdm.ko`): useful
  only while several PCI drivers attach it; with one, it is a second
  file to load for nothing.
- A lock around the child's interrupt callback instead of the teardown
  order: `chn_intr()` must run without `scp->lock`, since the channel
  methods take `scp->lock` under the channel lock, so a lock that
  covers the callback has to be a third one, held across `chn_intr()`.
  Tearing the interrupt down first, as `hdac_detach()` does, needs no
  lock.
- No laptop list, and a tunable to force the microphones instead: no
  data from Linux in the tree, but the ThinkBooks and other laptops in
  the list would need the tunable to record.
- A table of measured DC offsets per laptop model instead of the filter
  (wulf's idea, since the offset is the same on every ThinkBook he
  saw): no computation, but it needs a measurement for each model and
  does not mute the start burst. The filter works on any laptop.
- Remove the DC offset in user space (each application, or a sound
  server): every program would have to do it, and the start burst would
  still reach them. In the driver it costs one pass over the new samples.
- A filter with a higher cutoff (say 20 Hz) follows the drift of the
  first 500 ms better but starts to touch low notes; 7.5 Hz leaves all
  audible sound alone.
- Add `device snd_acp` to GENERIC: every amd64 kernel would carry it.
  With `MODULE_PNP_INFO` the module is loaded only on machines with an
  ACP; on an ACP without microphones it loads, attach fails, and it
  stays unused.

What it does not do: no wake on voice, no I2S or SoundWire devices, no
revision 0x62 (listed by Linux's `yc/` with pin configurations 10 to 14
reserved; no machine to test), and no revisions 0x7D-0x7F (another
interrupt layout, no Linux PDM support yet). The drift of the first
half second is reduced, not removed. The ACP stays powered from attach
to detach, where Linux resets it 2 s after use; measured on the package
energy counter, keeping it powered made no difference.

## 4. Tested

Current code, 2026-12-08 and 2026-12-10: `snd_acp.ko` built against the
source of each machine's running kernel and loaded with `kldload`. On
the mini PC and the server, a test build adds `printf`s of the poll
counts and detection inputs, and a tunable that attaches the `pcm`
child without microphones, to run the DMA. The laptop rows without the
IOMMU ran on the code before the DMA tag, stop-flag and shift changes
(2cf043c6920f); without the IOMMU the child's tag is the same.

| Machine | Test | Result |
|---|---|---|
| mini PC, 0x60 | load | `acp0: <AMD ACP 6.x Audio Coprocessor>`; PGFSM already 0; reset at the first read; pin config 10, `_WOV` 1, no `AcpDmicConnected`, not in the list: "no digital microphone", attach fails |
| mini PC, 0x60 | child forced, 3 s capture | 282 interrupts (94/s, 4 KB blocks); all zeros (no microphones); `kldunload` rc 0 |
| server, 0x63 | load | `acp0: <AMD ACP 6.3 Audio Coprocessor>`; PGFSM already 0; reset at the first read; pin config 10, `_WOV` 0: no microphone |
| server, 0x63 | child forced, 3 s capture | 282 interrupts; `kldunload` rc 0 |
| laptop, 0x70 | load, 3 s capture | `pcm6`, `rec = 0.75`; first 100 ms zero; mean 17 / 10 out of 32768; room noise -39.5 / -40.3 dBFS; 282 interrupts |
| laptop, 0x70, `hw.amdiommu.enable=1 hw.iommu.dma=1` | 3 s capture | 0 IOMMU faults; room noise -40.0 / -42.9 dBFS |
| same, with `bus_generic_get_dma_tag` instead of `acp_get_dma_tag()` | 3 s capture | 75 `Page Fault rid 0xc305 dom 9 acp0`, all samples zero |
| laptop, 0x70 | `devctl suspend acp0` during a recording, close it, `devctl resume acp0` | no interrupt in the next 2 s; 187 without the restart flag cleared at stop |
| all three | `kldunload` | rc 0, `acp0` detaches before the child; with plain `DRIVER_MODULE()`: "Device busy" |
| | module, amd64, each commit | no warning |
| | GENERIC + `device snd_acp` objects; module cross-built for arm64 | no warning (on 2cf043c6920f) |

Capture tests on the laptop, 2026-11-27, kernel built from main
748b510477b3 with the three commits (GENERIC-NODEBUG, booted once with
`nextboot`). They ran on the ACP 7.x-only version of the driver, whose
capture code is the current one apart from names, the module
declaration, the stop-path restart flag and two shifts now written as
multiplications:

| Test | Result |
|---|---|
| boot | devmatch loads the module; `acp700` on MSI (irq85), `pcm6`, `/dev/mixer6` with `rec = 0.75` |
| 5 s recording, then a second one | 1920000 bytes, 469 interrupts; first 100 ms zero; DC -63 / -63 dBFS, then -83 / -95 dBFS |
| `bitperfect=1` | DC -24.2 dBFS: the raw offset |
| `rec.volume=0`, `rec.mute=on` | all samples zero |
| `rec.volume=0.10` / `0.75`, channel 0 | peak -58.9 / -39.3 dBFS |
| started at level 0, unmuted at 1 s | zeros, then DC per 250 ms -47, -81 ... -87 dBFS: the filter seeds at the unmute |
| `devctl suspend/resume acp700` during a 5 s recording | 1920000 bytes in 5.49 s: the recording goes on |
| `devctl detach pcm6` | "Device busy" |
| `devctl detach acp700`, `devctl attach pci0:195:0:5` | records |
| `kldunload` during a recording | rc 0, the recording gets EINVAL, no panic |
| 440 Hz tone through the speakers during an 8 s recording (2026-12-08) | 440 Hz level rises from about -57 to -36 ... -49 dBFS while the tone plays |

PDM gain, 2026-11-24, quiet room: a 440 Hz tone played through the
laptop speakers, recorded by the microphones (3 s, Goertzel level,
[snd_acp_gain_level.py](snd_acp_gain_level.py)). The gain field is the
hardware's, measured with an earlier driver:

| Gain | Register test, channel 0 | `mixer -f /dev/mixer6 rec.volume=` | Mixer test, channel 0 |
|---|---|---|---|
| 0 | -85.1, -85.1, -85.4 dBFS | 0.10 | -85.3 dBFS |
| 1 | -79.1, -79.2, -79.4 | 0.30 | -79.4 |
| 2 | -72.9, -73.1, -73.1 | 0.60 | -73.5 |
| 3 | -67.0, -66.9, -67.1 | 1.00 (0.75, the default, gives the same gain) | -67.3 |

Each step adds 6 dB on both channels, and the room noise rises by about
as much: the gain scales the level, it does not improve the
signal-to-noise ratio.

Not tested: microphones on ACP 6.x and 6.3 (no such laptop here, and
wulf has none at the moment), the `AcpDmicConnected` and laptop-list
paths (no matching machine), suspend and resume on 6.x and 6.3,
revisions 0x6f, 0x71 and 0x72, an INVARIANTS/WITNESS kernel, a real
suspend to idle with a recording open, desktop applications, the INTx
fallback.

## 5. Review

[#124](https://ron-dev.freebsd.org/FreeBSD/src/pulls/124), christos and
wulf; [#136](https://ron-dev.freebsd.org/FreeBSD/src/pulls/136), wulf's
ACP 6.x drivers.

| Question | Answer | Where |
|---|---|---|
| One driver for every generation? (christos) | Yes: one module, the generation picked at probe from the revision, the differences in a table. | `struct acp_gen` |
| Files in `sys/dev/sound/pci/acp/`, like `hda/`; `sys/conf/files`, the `NOTES` sound section, plain `MAN=` (christos) | Yes. | `optional snd_acp acpi pci` |
| Detach removes the interrupt before `bus_generic_detach()` (christos) | `pcm_unregister()` always returns 0 in main, so the child cannot fail with EBUSY; the teardown order keeps a running handler away from the freed channel, as `hdac_detach()` does. A lock instead: see the alternatives. | `acp_detach()` |
| `reg_read()`/`reg_write()` unprefixed (christos) | Renamed. | `acp_read_4()`, `acp_write_4()` |
| The `_DSD` reader duplicates `acpi.c` (christos) | `acpi_find_dsd()` works on a `struct acpi_device` and checks only the first UUID pair; the DMIC node has no `device_t`. One copy here, used for both properties. | `acp_get_dsd_int()` |
| Is a `dc_filter` sysctl needed? | Only to read raw samples, which is what `dev.pcm.%d.bitperfect` already means. | no sysctl |
| Why only one interrupt status register? | PDM is enabled only in `ACP_EXTERNAL_INTR_CNTL`, so it latches only in `ACP_EXTERNAL_INTR_STAT`, as Linux's PS driver checks. | `acp_intr()` |
| One format? | Every Linux AMD PDM path accepts only S32_LE (wulf: same on ACP 6.x). The array stays: pcm(4) walks a zero-terminated format list. | `acp_pdm_fmt[]` |
| A mixer control? | wulf pointed out the gain bits; #136 had `igain`. wulf has no strong opinion between `igain` and `rec`: `rec` here, with level 0 muting. | `acp_pdm_mixer_set()` |
| How does `getptr` work? | A 64-bit byte counter that goes on across recordings: (count - start) modulo the ring, in whole frames, as Linux's PS PDM driver does. | comment above `acp_pdm_chan_getptr()` |

A review of the three commits with the FreeBSD commit-review prompt
(2026-12-10) found one runtime bug, the child's DMA tag (section 3,
measured in section 4), and minor points, all changed: the stop-path
restart flag, left shifts of negative values in the DC filter, the poll
bound and the laptop-list origin in the first commit message, and two
`bool` fields placed apart from the others in `acp.h`. It also listed
places where the driver is stricter than Linux, kept as they are: on
7.x Linux's older `acp` driver accepts microphones on `_WOV` alone
without the DMIC node, and Linux's `yc/` routes PDM for pin
configurations 16 and up; no machine here needs either.
