# The built-in camera of the HP ZBook Ultra G1a: how it works, and what FreeBSD needs

This is a study of the laptop's built-in camera, written so that a first-year
computer science student can follow it: you know C and roughly what an
operating system does, but not cameras, GPUs or FreeBSD drivers. The goal is to
write a FreeBSD driver for it. This first part explains the hardware and
records what the Linux driver does, measured on the laptop, so the FreeBSD
driver can be written from this description instead of from the Linux code.

Status (2026-12-07): the camera works on Linux, and on FreeBSD 16 with the
`amdisp.ko` driver (drm-kmod branch `pr/amdisp`): `/dev/video0`, NV12 and
YUYV, ten sizes from 640x360 to 2888x1808, 30 fps, with the ISP firmware of
2025-08 or later. Section 4 describes the driver. Hardware context: [HP.ZBook.Ultra.G1a.md](../HP.ZBook.Ultra.G1a.md#cameras-isp-41--sensors).
Raw traces: [amd_isp/](amd_isp/).

## 1. Background

### A camera is two chips, not one

A phone or laptop camera is usually split in two:

- The **sensor** turns light into numbers. Each pixel sees only red, green or
  blue (a "Bayer" mosaic), the values are noisy, and the colours are wrong
  until corrected. This raw data leaves the sensor over a fast serial link
  called **MIPI CSI-2**.
- The **image signal processor (ISP)** turns raw data into a usable picture:
  it fills in the missing colours, removes noise, sets exposure and white
  balance, and writes the result to memory in a standard format.

On this laptop the sensor is an **OmniVision OV05C** (5 megapixels, the RGB
camera) and the ISP is **AMD ISP 4.1**, a block inside the Strix Halo chip, next
to the GPU. A second sensor, a **Himax HM1092**, is an infrared camera for face
login; no operating system drives it today. A USB webcam is different: it
contains its own ISP and sends finished pictures over USB, so it needs only a
generic driver (`uvideo(4)` on FreeBSD).

### Firmware does the hard part

The ISP contains its own small processor (the driver calls it the "CCPU")
running AMD firmware. That firmware programs the sensor over its private I2C
bus, runs the exposure and colour algorithms, and fills memory buffers with
pictures. The operating system's driver only:

1. powers the ISP on and starts its firmware,
2. gives it memory and tells it which format and size to produce,
3. hands it empty buffers and takes back full ones,
4. stops it and powers it off.

So there is no sensor driver in Linux for the OV05C: the firmware knows the
sensor. The firmware file is `amdgpu/isp_4_1_1.bin`; on FreeBSD it is
packaged and loaded with amdgpu (`amdgpu_isp_4_1_1_bin.ko`), but the
packaged build (2025-02) never reaches this sensor (section 4).

### Talking to the firmware: command and response rings

The driver and the firmware share memory. Commands go through **ring
buffers**: a fixed-size array used as a queue, with a write pointer (advanced
by the producer) and a read pointer (advanced by the consumer), both stored in
ISP registers. The driver writes a command and moves the write pointer; the
firmware reads it, executes it, and writes a response into another ring, then
raises an **interrupt** so the driver knows to read it. The trace below shows
two response rings ("fw resp thread [0]" and "[1]").

### Memory the ISP can reach

The ISP is part of the GPU, so it reaches memory through GPU addresses, not
CPU addresses. Every buffer the firmware uses is a GPU buffer object with a
GPU address (the `gpuva 0x7fff...` and `mc=0x7fff...` values in the trace).
In Linux the camera driver asks amdgpu to allocate them: a 100 MB pool for the
firmware's own use, small "meta info" buffers, and one buffer per frame.

### Power, clocks and the SMU

The ISP is off until used. The chip's power manager, the **SMU** (System
Management Unit, see [amdsmu_strix_halo.md](amdsmu_strix_halo.md)), switches
it on and off by message: `PowerUpIspByTile` and `PowerDownIspByTile` with the
mask `0x7ff` (all eleven ISP "tiles"), and sets its minimum clocks with
`SetHardMinIspxclkByFreq` and `SetHardMinIspiclkByFreq` (argument `0x314`, 788, presumably MHz).
amdgpu sends these messages; drm-kmod on FreeBSD (master, Linux 6.14) has
the message numbers but not the code that sends them (added to Linux later,
commit fba8d147472e).

### How the pieces are found

amdgpu discovers the ISP as IP block `isp_v4_1_1`. In Linux, amdgpu then
creates three child devices that share the GPU's register window: the capture
device (`amd_isp_capture`, ISP registers, the PHY registers for the MIPI link,
and the ISP interrupts routed through amdgpu's interrupt handler), an I2C
controller and a pin controller. ACPI describes the sensors (`_DDN`
"OV05C-RGB" and "HM1092-IR") and the ISP (`AMDI0201`, `\_SB.ISP1`).

```mermaid
flowchart LR
  subgraph SoC["Strix Halo chip"]
    subgraph GPU["GPU (amdgpu)"]
      ISP["ISP 4.1<br/>CCPU + firmware"]
      MEM["GPU memory<br/>(buffers by GPU address)"]
      IH["interrupt handler"]
    end
    SMU["SMU<br/>power and clocks"]
  end
  SENSOR["OV05C sensor"] -- "MIPI CSI-2<br/>raw pixels" --> ISP
  ISP -- "I2C (firmware)" --> SENSOR
  ISP -- "writes NV12/YUYV frames" --> MEM
  ISP -- "response ready" --> IH
  DRV["camera driver"] -- "commands in a ring" --> ISP
  IH --> DRV
  DRV -- "PowerUpIspByTile, clocks<br/>(through amdgpu)" --> SMU
  APP["application<br/>V4L2: /dev/video0"] --> DRV
```

### What the application sees: V4L2

Applications use **V4L2** (Video4Linux2), a set of `ioctl()` calls on
`/dev/videoN`: ask the capabilities, pick a format and size, request buffers,
map them with `mmap()`, queue them, start streaming, and dequeue each filled
buffer. FreeBSD 16 implements this interface in the kernel as `video(4)`
(`sys/dev/video/video.c`, commit 9c9428825f4c, 2026-08): the framework owns
`/dev/videoN`, the buffers and the ioctls, and a hardware driver only fills in
the methods of `sys/dev/video/video_if.m` (formats, frame sizes, controls,
`start_stream`, `stop_stream`) and calls `video_buf_done()` for each finished
frame. `uvideo(4)` (USB cameras) and `fwcam(4)` (FireWire) are written this
way.

## 2. What Linux does, measured

Ubuntu, Linux 7.0.0-43, module `amd_isp4_capture`. The device:

```
amd_isp_capture (platform:amd_isp_capture):
	/dev/video0
	/dev/media0
```

Formats: NV12 and YUYV, every size from 640x360 to 2888x1808, all at 30
frames per second. NV12 is "4:2:0": a full-size brightness (Y) plane, then a
half-size plane of interleaved colour (U, V) samples; a 1920x1080 frame is
1920 x 1080 x 1.5 = 3110400 bytes, which the driver splits into two parts of
2073600 and 1036800 bytes.

How to repeat the capture (with the privacy shutter open: closed, every frame
is black, brightness 2 to 9 out of 255):

```
sudo apt-get install v4l-utils
v4l2-ctl -d /dev/video0 --set-fmt-video=width=1920,height=1080,pixelformat=NV12 \
    --stream-mmap=4 --stream-count=60 --stream-to=cam.nv12
ffmpeg -f rawvideo -pix_fmt nv12 -s 1920x1080 -i cam.nv12 -frames 1 frame.png
```

Measured: 29.66 frames per second, correct picture. The driver's debug output
for one 30-frame session (dynamic debug on the `isp4` source files and on
amdgpu's `smu_cmn.c`) is in
[amd_isp/linux_stream_debug.txt](amd_isp/linux_stream_debug.txt), and the
number of calls per driver function (ftrace `function_graph` on the module)
in [amd_isp/linux_stream_function_counts.txt](amd_isp/linux_stream_function_counts.txt).

Nothing happens to the hardware when the device is opened or the format is
set: the ISP is powered and its firmware started only when streaming starts,
and everything is shut down again when streaming stops.

### The session step by step

Times are from the kernel log of that session (seconds since boot).

| Time | Step | Evidence in the log |
|---|---|---|
| 58.835 | streaming requested; power the ISP | `enable isp_subdev module`, `PowerUpIspByTile` (0x7ff) |
| | set minimum ISP clocks | `SetHardMinIspxclkByFreq`, `SetHardMinIspiclkByFreq` (0x314) |
| 58.858 | firmware boots (22 ms) | `ISP CCPU FW boot success` |
| | start the two response-ring readers | `[0] fw resp thread started`, `[1] ...` |
| | give the firmware its memory pool | `send fw mem pool 0x7fff03018000(104857600)` |
| | choose sensor and pipeline | `isp4fw_sensor_id 0, pipeId 0x5f91 EnableTnr 1` (TNR: temporal noise reduction) |
| | describe the output channel | `channel:prev,fmt NV12,w:h=1920:1080,lp:1920,cp1920` |
| | commands to the firmware | `SET_STREAM_CONFIG`, `SET_OUT_CHAN_PROP`, `ENABLE_OUT_CHAN` |
| | queue empty frame buffers | `SEND_BUFFER` commands; the driver waits until at least 4 are queued (`no send start, required 4, buf sent 1`) |
| 59.061 | start the stream | `START_STREAM` |
| 59.154 | first frame (93 ms after start) | `ts:...,streamId:1,poc:1,...,status:ISP4FW_BUFFER_STATUS_DONE(3)` |
| | each frame: interrupt, response, buffer returned to the application, a new buffer queued | about 33 ms apart (`ts` values 59160648988, 59195692966, 59230623212 ns) |
| 60.204 | stop | `ENABLE_OUT_CHAN` (disable), `STOP_STREAM`, `wait stop stream suc` |
| | stop the ring readers, power the ISP off | `fw resp thread quit`, `PowerDownIspByTile` (0x7ff), `power off isp_subdev suc` |

The firmware commands seen, with the identifiers the driver prints:

| Command | Identifier | Role |
|---|---|---|
| `SET_STREAM_CONFIG` | 0x02010001 | sensor, pipeline, stream settings |
| `SET_OUT_CHAN_PROP` | 0x02010003 | output format, width, height, line pitch |
| `ENABLE_OUT_CHAN` | 0x02010005 | turn an output channel on or off |
| `START_STREAM` | 0x02010007 | start capturing |
| `STOP_STREAM` | 0x02010008 | stop capturing |
| `SEND_BUFFER` | 0x02040001 | hand the firmware an empty frame buffer |

In one 30-frame session the driver sent 83 commands, the ISP raised 96
interrupts, and 285 firmware responses were read (including firmware log
messages, `isp_fw_log_print`).

```mermaid
sequenceDiagram
  participant App as application
  participant Drv as camera driver
  participant AMD as amdgpu / SMU
  participant FW as ISP firmware
  App->>Drv: set format NV12 1920x1080, request and queue buffers
  App->>Drv: STREAMON
  Drv->>AMD: PowerUpIspByTile(0x7ff), set ISP clocks
  Drv->>FW: boot firmware (22 ms)
  Drv->>FW: memory pool (100 MB), meta info buffers
  Drv->>FW: SET_STREAM_CONFIG, SET_OUT_CHAN_PROP, ENABLE_OUT_CHAN
  Drv->>FW: SEND_BUFFER x N
  Drv->>FW: START_STREAM
  loop every 33 ms
    FW-->>Drv: interrupt + "buffer done" response
    Drv-->>App: filled buffer (DQBUF)
    App->>Drv: buffer back (QBUF)
    Drv->>FW: SEND_BUFFER
  end
  App->>Drv: STREAMOFF
  Drv->>FW: ENABLE_OUT_CHAN (off), STOP_STREAM
  Drv->>AMD: PowerDownIspByTile(0x7ff)
```

### The register level

To see the registers, Linux's `mmiotrace` tracer logs every read and write
the driver makes to the memory-mapped registers it maps. A **register** here
is a 32-bit value at an address inside the GPU's register window (a PCI BAR,
the window of addresses through which the CPU talks to the device). The
camera driver maps one window, `0xa0300000` (size `0x629a5`); offsets below
are relative to it. Full trace of one 10-frame session (768 accesses to 52
registers): [amd_isp/linux_stream_mmio.txt](amd_isp/linux_stream_mmio.txt).

The roles in the right-hand column are inferred from the access pattern and
the values, not documented by AMD.

| Offset | Accesses | Pattern | Inferred role |
|---|---|---|---|
| `0x60000` | W | `0x7ff` at start, `0` at stop | enable the eleven ISP tiles (same mask as the SMU message) |
| `0x62054` | R/W | `0x50000` to `0x10000` at start, back at stop | firmware processor held/released (bit `0x40000`) |
| `0x62000` | R/W | `3` to `2` at start, `3` then `0` at stop | firmware processor reset (bit 0) |
| `0x62058` | W then R | written `0`, read `0x2000`, `0x2000`, `0x2402` | boot status: the driver polls until the firmware reports ready |
| `0x62010` | R/W, 143 | `0x410000`, toggles `0x400000`/`0x410000` | interrupt enable mask |
| `0x62014` | R, 43 | `0x10000` when a response is pending | interrupt status |
| `0x62018` | W, 45 | writes back the status bit | interrupt acknowledge |
| `0x62170`-`0x62180` | W once, then 43 W / 86 R | base (low, high `0x7fff`), size `0xa00`, read pointer `0x6217c`, write pointer `0x62180` | command ring: the driver advances the write pointer once per command (43 commands) and reads the firmware's read pointer |
| `0x62210`-`0x62220` | W once, then 52 W / 104 R | same layout, size `0xa00` | response ring: the firmware advances the write pointer `0x62220`, the driver advances the read pointer `0x6221c` |
| `0x62184`, `0x62198`, `0x621ac`, `0x62224`, `0x62238`, `0x6224c` | W once each | same five-register layout, size `0xa00` | further command and response rings, set up but idle here |
| `0x62148`-`0x62158` | W once | base, high `0x7fff`, size `0x200000` | 2 MB ring, probably the firmware log |

Each ring is five registers: GPU address low, GPU address high, size in
bytes, read pointer, write pointer. Which ring is which was confirmed by
dumping their memory (next section): the commands sit in the ring whose base
is programmed at `0x62170`. A first reading of this trace had the two swapped. The high half `0x7fff` matches the GPU
addresses of every buffer in the debug log (`0x7fff...`).

The start-up order, from the trace:

1. write `0x7ff` to `0x60000`;
2. clear bit `0x40000` of `0x62054` and bit 0 of `0x62000` (with `0x62058`
   cleared first): the firmware processor starts;
3. program every ring (base, size, pointers to 0);
4. poll `0x62058` until it reads `0x2402` (about 2 ms here);
5. enable interrupts in `0x62010` (`0x410000`);
6. from then on: write a command into the command ring and advance
   `0x62180`; on an interrupt, read `0x62014`, acknowledge in `0x62018`,
   read responses up to `0x62220` and advance `0x6221c`.

Stopping reverses it: set bit `0x40000` of `0x62054`, set bit 0 of
`0x62000` (value 3), then write `0` to `0x62000` and `0x60000`.

The trace shows only one window: the PHY registers of the MIPI link (the
second memory resource amdgpu gives the camera driver) were not accessed by
the driver in this session.

### The command and response layouts

To see what each command carries, Linux **kprobes** were placed on the
driver: a kprobe is a breakpoint the kernel can put on any function entry
and log chosen memory without stopping. One probe logged the identifier,
payload size and payload of every command sent; a return probe logged every
16-word response read from the response ring. Decoded output of one 5-frame
session: [amd_isp/linux_stream_commands.txt](amd_isp/linux_stream_commands.txt).
Field meanings are inferred from the values (sizes, addresses, the debug log),
not documented by AMD. All words are 32-bit little-endian.

`SEND_BUFFER` (`0x02040001`, 48 bytes) hands the firmware one memory buffer,
described as up to three (address low, address high, size) triplets, one per
plane:

| Word | Pool | Meta info | NV12 frame |
|---|---|---|---|
| 0: buffer type | `0xf` | `0xa` | `0x8` |
| 1 | 0 | 0 | 0 |
| 2 | 4 | 4 | 4 |
| 3, 4: plane 0 GPU address | `0x7fff03018000` | `0x7fff00878000` | `0x7fff01857000` |
| 5: plane 0 size | `0x6400000` (100 MB) | `0x8000` (32 KB) | `0x1fa400` (2073600, Y plane) |
| 6, 7: plane 1 GPU address | 0 | 0 | `0x7fff01a51400` |
| 8: plane 1 size | 0 | 0 | `0xfd200` (1036800, UV plane) |
| 9-11: plane 2 | 0 | 0 | 0 |

So the firmware's 100 MB working memory, the eight 32 KB "meta info"
buffers (per-frame results) and the frame buffers all go through the same
command, told apart by the type word.

| Command | Bytes | Payload seen | Inferred fields |
|---|---|---|---|
| `SET_STREAM_CONFIG` `0x02010001` | 20 | `1 0 0x5f91 1 0` | word 2: pipeline id (`pipeId 0x5f91` in the debug log), word 3: temporal noise reduction on (`EnableTnr 1`) |
| `SET_OUT_CHAN_PROP` `0x02010003` | 28 | `0 1 0x780 0x438 0x780 0x780 0` | channel 0 (preview), format 1 (NV12), width 1920, height 1080, luma pitch 1920, chroma pitch 1920 |
| `ENABLE_OUT_CHAN` `0x02010005` | 8 | `0 1` | channel 0, enable (at stop: disable) |
| `START_STREAM` `0x02010007` | 0 | none | |

Every response is 16 words (64 bytes):

| Word | Command done | Frame done |
|---|---|---|
| 0 | response sequence number | response sequence number (own counter) |
| 1: response type | `0x00010001` | `0x00030001` |
| 2 | sequence number of the command | meta info buffer address low |
| 3 | command identifier | meta info buffer address high (`0x7fff`) |
| 4 | 0 | `0xd38` (3384, probably the bytes of meta info written) |
| 5 | 0 | changes every frame (probably a timestamp or frame counter) |
| 6-14 | 0 | 0 |
| 15: checksum | 32-bit sum of words 0-14 | 32-bit sum of words 0-14 |

The checksum rule was checked by hand on both kinds, for example
`1 + 0x10001 + 0x2b + 0x2040001 = 0x205002e`.

The frame loop is therefore: the firmware returns a "frame done" pointing at
a meta info buffer (which describes the finished frame); the driver gives
that meta info buffer back and queues the next frame buffer, two
`SEND_BUFFER` commands per frame.

### The ring entries and the meta info buffer, from memory

`bpftrace` read the shared memory directly, through the driver's own state
(typed with the module's BTF type information, no module reload): the
command ring right after `START_STREAM` was sent, and the first meta info
buffer during streaming. Dumps:
[amd_isp/linux_command_ring.txt](amd_isp/linux_command_ring.txt) and
[amd_isp/linux_meta_info.txt](amd_isp/linux_meta_info.txt).

The command ring is the first ring of the ISP's command/response memory
(GPU address `0x7fff09418000` in that session). Each command is a 64-byte
entry, the same shape as a response:

| Word | Content | Example (`SET_OUT_CHAN_PROP`) |
|---|---|---|
| 0 | sequence number, counting every command since the module loaded | `0x4e` |
| 1 | command identifier | `0x02010003` |
| 2-13 | payload, 48 bytes, zero-padded (the payloads of the previous section) | `0 1 0x780 0x438 0x780 0x780 0 ...` |
| 14 | 0 in every entry (stream and flag fields, unused here) | `0` |
| 15 | checksum: 32-bit sum of words 0-14 | `0x02011b0a` |

The 17 entries present after `START_STREAM` were, in order: the memory pool,
`SET_STREAM_CONFIG`, `SET_OUT_CHAN_PROP`, `ENABLE_OUT_CHAN`, eight meta info
buffers, four frame buffers, `START_STREAM`. All 17 checksums match the rule.

The meta info buffer (32 KB) describes one finished frame. Non-zero fields at
the start:

| Offset | Value | Inferred meaning |
|---|---|---|
| `0x00` | 1 | frame number (the debug log's `poc:1`) |
| `0x08` | `0xa7bea99d` | changes every frame: timestamp (same role as word 5 of "frame done") |
| `0x10`, `0x14` | 1, 3 | preview channel enabled, buffer status 3 = done (debug log: `en:1,stat:ISP4FW_BUFFER_STATUS_DONE(3)`) |
| `0x30`-`0x40` | 1, 1920, 1080, 1920, 1920 | format NV12, width, height, the two line pitches |
| `0x48` | 8 | buffer type of the frame (as in `SEND_BUFFER`) |
| `0x50`-`0x64` | `0x7fff01857000`, 2073600, `0x7fff01a51400`, 1036800 | the frame buffer's two planes: tells the driver which buffer is finished |
| `0x9c`, `0xa0` | 2888, 1624 | the sensor's raw frame size |

From `0x798` on there are further values (counters and what look like
statistics), not needed to deliver frames.

## 3. What a FreeBSD driver needs

| Piece | Linux | FreeBSD today | Work |
|---|---|---|---|
| `/dev/video0`, V4L2 ioctls, buffers | V4L2 core | `video(4)` | none: implement `video_if` methods |
| find the ISP, registers, interrupts | amdgpu child devices | amdgpu (drm-kmod) has the IP block | expose registers, interrupts and buffer allocation to a camera driver |
| ISP power and clocks | amdgpu SMU messages | message numbers only (drm-kmod) | send `PowerUpIspByTile`/`PowerDownIspByTile` and the two clock messages |
| firmware | `isp_4_1_1.bin` | packaged, loaded, but a 2025-02 build | the 2025-08 build |
| firmware boot, rings, commands | `amd_isp4_capture` (about 4000 lines) | nothing | the core of the work |
| sensor | firmware | firmware | none |

Two rules shape the work:

- **No copying.** `amd_isp4_capture` is licensed GPL-2.0+, which cannot go
  into the FreeBSD base system. The FreeBSD driver is written from behaviour
  and interface facts (command identifiers, register roles, message order,
  measured timings) like the ones in this document, not from the Linux source.
- **The GPU driver is not in base.** amdgpu comes from the `drm-kmod` port,
  so the camera driver either lives there too, or amdgpu exports a small
  interface (registers, interrupts, GPU buffers, SMU messages) that a driver
  in base can use.

## 4. The FreeBSD driver

The driver is two commits on drm-kmod master (Linux 6.14), branch
`pr/amdisp` of github.com/ocochard/drm-kmod:

1. `amdgpu: Export the ISP 4.1 block to a FreeBSD camera driver`: a
   FreeBSD-only glue inside amdgpu, `amdgpu_isp_freebsd.c` and
   `amdgpu_isp_freebsd.h` (BSD-2-Clause).
2. `amdisp: Add a video(4) driver for the AMD ISP 4.1 camera`: the camera
   driver, `amd/amdisp/amdisp.c`, a separate module `amdisp.ko`.

It needs FreeBSD 16 (`video(4)`) and the ISP firmware of August 2025 or
later (see "The ISP firmware version" below).

### What FreeBSD already has, and what is missing

Checked in drm-kmod master and FreeBSD main:

- amdgpu already runs the ISP's hardware init (`isp_v4_1_1.c`, MIT
  licensed). It requests the firmware and hands it to its security
  processor (PSP) as `AMDGPU_UCODE_ID_ISP` (`amdgpu_isp.c`), which places
  it in memory at init. The camera driver never uploads the firmware; it
  only releases the ISP processor from reset (the boot handshake above).
- That init does nothing visible on FreeBSD. In Linux it creates the
  camera child devices with `mfd_add_hotplug_devices()`, and FreeBSD's
  LinuxKPI version of that function is an empty stub
  (`sys/compat/linuxkpi/common/include/linux/mfd/core.h`: `pr_debug("%s:
  TODO\n")`). The interrupt mapping the children use,
  `amdgpu_irq_create_mapping()`, returns 0 on FreeBSD (`amdgpu_irq.c`,
  `#elif defined(__FreeBSD__) return (0)`).
- The facts the camera driver needs from amdgpu are in that MIT file: the
  ISP window starts at the GPU register base, and the ISP raises its
  interrupts on amdgpu's interrupt ring as sources `ISP_RINGBUFFER_WPT9` to
  `WPT16`.
- Missing in drm-kmod: the code that sends the ISP power and clock
  messages (Linux's `dpm_set_isp_enable`), the GPU memory helpers for the
  camera (Linux's `isp_kernel_buffer_alloc()`), and the GPIO lookup table
  for the enable line (Linux's `GPIO_LOOKUP("AMDI0030:00", 85,
  "enable_isp", ...)`). All three came to Linux after 6.14.
- `video(4)` provides everything on the application side. Its buffers are
  ordinary kernel memory owned by the framework; a driver fills one with
  `video_buf_acquire()`, `video_buf_write()` and `video_buf_done()`, as
  `uvideo(4)` does for each USB frame.

### Structure

Both parts live in the drm-kmod port, because the camera needs amdgpu's
internals (its register mapping, interrupt ring, GPU memory manager and
SMU), which exist only there.

```mermaid
flowchart TB
  APP["application (v4l2-ctl, VLC, a browser)"] -->|"V4L2 ioctls on /dev/video0"| VIDEO["video(4)<br/>framework in base"]
  VIDEO -->|"video_if methods"| AMDISP["amdisp.ko<br/>child of acpi0, ACPI node ISP1"]
  AMDISP -->|"video_buf_acquire/write/done"| VIDEO
  AMDISP -->|"registers, GTT buffers,<br/>SMU requests"| GLUE["amdgpu_isp_freebsd.c<br/>(inside amdgpu.ko)"]
  GLUE -->|"interrupt hook, stop callback"| AMDISP
  AMDISP -->|"GPIO 85"| GPIO["amdgpio(4)"]
  GLUE --> AMDGPU["amdgpu (drm-kmod)"]
  AMDGPU --> HW["ISP 4.1 hardware + firmware"]
```

**The glue** gives `amdisp.ko` a small interface in plain C types, so that
amdisp builds without the LinuxKPI headers. amdgpu calls
`amdgpu_isp_freebsd_attach()` from the ISP block's `hw_init` and
`amdgpu_isp_freebsd_detach()` from its `hw_fini` (two `#ifdef __FreeBSD__`
lines in `amdgpu_isp.c`). The glue publishes only ISP version 4.1.1, the
register layout amdisp was written for.

| Function | Does |
|---|---|
| `amdgpu_isp_fbsd_present()` | 0 when amdgpu has an ISP 4.1.1 block ready, `ENXIO` otherwise |
| `amdgpu_isp_fbsd_rd()`, `_wr()` | read or write a 32-bit ISP register through amdgpu's register mapping |
| `amdgpu_isp_fbsd_alloc()`, `_free()` | a GTT buffer object (system memory the GPU can reach), with its CPU pointer and GPU address |
| `amdgpu_isp_fbsd_smu()` | one of the four ISP SMU messages: `PowerUpIspByTile`, `PowerDownIspByTile`, `SetHardMinIspxclkByFreq`, `SetHardMinIspiclkByFreq` |
| `amdgpu_isp_fbsd_register()`, `_unregister()` | install the camera driver's interrupt hook and stop callback |

For the interrupts, amdgpu's dispatcher has a second path next to the
Linux mapping: a source registered with `amdgpu_irq_add_id()` for an IH
client and a source number gets its `process` callback called. The glue
registers the eight ring sources for IH client ISP
(`SOC15_IH_CLIENTID_ISP`) when the ISP block initializes, and forwards each
interrupt to the hook. The stop callback runs from `hw_fini`, before amdgpu
tears the ISP block down.

**The camera driver** is a newbus driver on the ACPI bus. It attaches to
the ISP's own ACPI node, `AMDI0201` (`\_SB.ISP1`), and only when the sensor
node `OMNI5C10` exists: the stream set-up and GPIO 85 are those of this
camera module, and Linux sets the GPIO up only for that sensor
(`isp_v4_1_1.c`: `if (!strcmp("OMNI5C10", acpi_device_hid(acpi_dev)))`). It
registers with `video(4)` and gets `/dev/video0`.

Alternatives considered:

| Option | Why not |
|---|---|
| a child of `nexus` added by an identify method | attaches on any machine, with no hardware node behind it, and gets no suspend order relative to the GPU |
| a child of amdgpu's device | not tried: amdgpu's device belongs to LinuxKPI's PCI glue, and the ACPI node already describes the ISP |
| the driver in FreeBSD base | it needs amdgpu's internals, which are in the port |
| the ISP writing into the `video(4)` buffers directly (no copy) | `video(4)` buffers are not visible to the GPU; the copy is 3 MB per 1080p frame, about 93 MB/s at 30 fps, the way `uvideo(4)` works |

### How the `video(4)` methods map to the protocol

| `video_if` method | `amdisp` does |
|---|---|
| `querycap`, `enum_format`, `enum_framesizes`, `enum_frameintervals` | report NV12 and YUYV, ten sizes from 640x360 to 2888x1808, 30 fps (static tables) |
| `try_format`, `set_format`, `get_format` | snap the request to the nearest supported size by area, remember size and format; no hardware access; `set_format` is refused while streaming |
| `start_stream` | GPIO 85 low, 25 ms, high, 10 ms; allocate the 16 MB ring buffer and the 2 MB log ring; `PowerUpIspByTile(0x7ff)`, both ISP clocks at `0x314`; tiles on (`0x60000`), hold the processor, program the eight rings and the log ring, release the processor, poll `0x62058` for `0x2402`, interrupts on (`0x410000`); then the cleared 100 MB memory pool, `SET_STREAM_CONFIG`, `SET_OUT_CHAN_PROP`, `ENABLE_OUT_CHAN`, eight meta info buffers, four frame buffers, `START_STREAM`, four more frame buffers; then start the service thread |
| interrupt | the hook sets a pending flag and wakes the service thread |
| service thread | read the response ring; on "frame done", find the frame buffer from the meta info, copy a finished frame into a `video(4)` buffer, give the meta info buffer and the frame buffer back with `SEND_BUFFER` |
| `stop_stream` | stop the thread, `ENABLE_OUT_CHAN` off, `STOP_STREAM`, each waited for; processor held and reset, tiles off, `PowerDownIspByTile(0x7ff)`, free the buffers, GPIO 85 low |
| `device_suspend`, `device_resume` | stop a running stream, restart it on resume |

Frame buffers are allocated for the largest mode (2888x1808 YUYV, about
10.4 MB each), so they fit every format. In NV12 the UV plane starts right
after the width x height bytes of Y; the line pitch is the width (NV12) or
twice the width (YUYV, firmware format `7`, against `1` for NV12).

### Contexts and locks

| Context | Runs | Locks |
|---|---|---|
| an application's ioctl | the `video_if` methods | `video(4)` holds its `cfg_sx`; start, stop and `set_format` take `sc_lock` (sx) |
| amdgpu's interrupt thread | the glue's `process` callback, then `amdisp_intr()` | the glue's `isp_intr_mtx`; amdisp's `sc_mtx` to set `sc_pending` |
| the service thread | response reading, frame copy, buffer re-queue | `sc_mtx` only around its sleep; while streaming it is the only code that touches the rings |
| suspend and resume | `amdisp_suspend()`, `amdisp_resume()` | `sc_lock` |
| amdgpu's `hw_fini` | the stop callback | the glue's `isp_client_sx`, then `sc_lock` |

The lock order is `cfg_sx` before `sc_lock` before `video(4)`'s `vd->mtx`,
and `isp_client_sx` before `sc_lock`; no path takes them the other way. The
thread sleeps with `msleep()` on `sc_mtx` and the interrupt hook sets
`sc_pending` under the same mutex, so a wake-up between a ring read and the
sleep is not lost. Stopping clears `sc_streaming` under `sc_mtx` and waits
for the thread to exit before it sends the stop commands, so the stop
commands never race with a re-queue from the thread.

amdgpu's ISP block has no suspend function, and the ISP loses its state
over a suspend. The ACPI bus suspends its children in reverse order
(`bus_generic_suspend()` in `sys/kern/subr_bus.c`: "Suspend children in
the reverse order") and resumes them in order. `\_SB.ISP1` comes after
`\_SB.PCI0` among `acpi0`'s children, so amdisp stops the stream before the
GPU suspends and restarts it after the GPU has resumed.

### What the measurements decided

Each choice below rests on a measurement. Measurements made with the earlier
test driver (sysctl switches, polling, debug output) are marked as such.

**The ISP firmware version.** With the firmware FreeBSD packages today, the
ISP boots and accepts the whole stream set-up (all 19 commands answered),
but no frame comes. Instead the firmware sends a notification
`0x00030002` with code `0xe`, 1.1 s after `START_STREAM`, whose word 3 is
the sequence number of `START_STREAM`. Watching the ISP's first I2C
controller (DesignWare, at `0x66400`) showed why (test driver): after
reading something at address `0x55`, the firmware talks to `0x50` for 98 ms
and never reaches the sensor at `0x10`. On Linux it goes from `0x55` to
`0x10` in about 6 ms. Register snapshots agree: the I2C target stays
`0x50` and the MIPI PHY (`0x66700`-`0x66728`) is never programmed. The two
systems did not run the same firmware:

| | Size | md5 | Build string |
|---|---|---|---|
| FreeBSD (`gpu-firmware-amd-kmod-isp-4-1-1`, drm-kmod-firmware tag `20260519`) | 6083536 | `6032620024ffecee4fb92eecc66a85ee` | `210721_SMDK 2025/02/14 06:51 E9925 7a54a07e` |
| Ubuntu (`linux-firmware-amd-graphics 20260319.git217ca6e4-0ubuntu3.1`), linux-firmware since 2025-08 | 3859408 | `c872d1bafabd9a274487d00c76bda924` | `210721_SMDK 2025/08/22 04:18 E9925 ccb1f23` |

With the 2025-08 file in `/boot/firmware/amdgpu/isp_4_1_1.bin` (and the
packaged `amdgpu_isp_4_1_1_bin.ko` moved aside), the firmware goes to the
sensor 6.1 ms after `0x55` and frames arrive. The fix belongs in the
firmware repository: freebsd/drm-kmod-firmware#45, see
[drm_kmod_firmware_isp_report.md](drm_kmod_firmware_isp_report.md).

**GPIO 85 at every stream.** Linux drives line 85 of the AMD GPIO
controller high at stream start and low at stop (traced above). Left high
between streams, the next `SET_STREAM_CONFIG` gets no answer (VLC:
`libv4l2: error turning on stream: Operation timed out`), so amdisp drops
it at every stop and at the start of every power-up. Between low and high
it waits 25 ms, because Linux notes the hardware needs at least 20 ms
(`isp4sd_pwroff_and_deinit`). The 10 ms after raising it was not measured.
The line is found through ACPI: the GPIO controller with `_HID`
`AMDI0030`, whatever its unit number.

**Eight frame buffers, four after the start.** With four frame buffers the
stream ran at 23.9 fps instead of 30. Averages over many frames pointed at a
slow clock, but the per-frame timestamps (`v4l2-ctl --verbose`) showed the
real pattern: three gaps of about 33.5 ms, then one of 67 ms, over and
over:

```
seq 100 delta 67.072 ms
seq 101 delta 33.657 ms
seq 102 delta 32.999 ms
seq 103 delta 34.001 ms
seq 104 delta 66.999 ms
```

The sensor runs at 30 fps and one frame in five is lost: 29.85 x 4 / 5 =
23.88. A counter showed it (test driver): 15 times per 60 delivered
frames, the firmware returned a meta info buffer with no frame in it,
because no frame buffer was queued when that sensor frame started. Linux
gives eight: `isp4_video.c` raises any buffer request to
`ISP4IF_MAX_STREAM_BUF_COUNT` (8), and its command trace shows four
`SEND_BUFFER` before `START_STREAM` and four after it. Sending all eight
before the start gets no frame at all. With four before and four after,
FreeBSD streams at 29.8 fps with no lost frame.

The averaging trap cost a long detour. Before the per-frame pattern was
seen, these were all measured and ruled out (test driver): the ISP clock
requests (skipped, `0x314`, 500, 1000, 1200: always 23.85-23.87 fps), the
order of the tile write and the clock requests, the sensor GPIO write, the
SMU messages (the same four on both systems, logged from boot), the SMU
feature mask (identical), the fabric and memory clocks (Linux still streams
29.85 fps at FCLK and UCLK 401 MHz), the sensor's frame timing registers
and its whole page 0 (identical on both systems), and the ISP's I2C speed
(105.3 us per register read on FreeBSD, 105.7 us on Linux).

**Wait for the done of the command just sent.** Each "command done"
carries the sequence number of its command in word 2. With eight buffers,
waiting for the first "command done" in the ring, whatever it answered,
reset the laptop twice and once left the ISP unable to boot until a reboot
(status `0x2400`). The kernel log, streamed to another machine during a
failing run, shows why (test driver):

```
sent cmd 0x02010005 seq 142                       ENABLE_OUT_CHAN (disable)
resp seq 140 ... w2 0x8c w3 0x2040001             done of a buffer re-queue
resp seq 141 ... w2 0x8d w3 0x2040001             done of a buffer re-queue
sent cmd 0x02010008 seq 143                       STOP_STREAM
resp seq 142 ... w2 0x8e w3 0x2010005             done of ENABLE_OUT_CHAN
stopped                                           ISP powered down
```

The dones of the last re-queues answered the waits for `ENABLE_OUT_CHAN`
and `STOP_STREAM`, and the ISP was powered down while the firmware was
still stopping, with frame buffers in flight. `amdisp_cmd_wait()` records
the sequence number at send time and returns only on the done whose word 2
matches; frames finishing meanwhile do not confuse it. `STOP_STREAM`'s own
done arrives about 44 ms after the command. While the stream stops, no
buffer is re-queued.

| Driver (test driver) | Starts | Result |
|---|---|---|
| four frame buffers | 20 | all streams OK, 23.9 fps |
| eight buffers, first "command done" accepted | 4, 1, 1 (three runs) | two laptop resets, one ISP that no longer boots |
| eight buffers, done matched by sequence number | 25 + 10 | all streams OK, 29.8 fps, no lost frame |

**A retry for the first command.** About one start in sixty gets no
answer to its first command after the firmware boot, the memory pool
`SEND_BUFFER` or `SET_STREAM_CONFIG`: 5 time-outs in about 244 starts of
the current driver, 2 in 150 starts of a variant. A full power cycle and a
second try recovered every one.
Each wait is bounded at 2000 ms: a whole start, all its commands included,
took 256 to 511 ms in 60 starts (DTrace on `amdisp_start`, one start
2048-4095 ms with a time-out and the retry). The boot poll waits up to
1000 ms for a boot measured at 2 ms.

**What the firmware is given, and what is checked.**

- The 100 MB memory pool is cleared before it is handed over: drm-kmod
  returned it with stale data in 21108 of its 25600 pages. Clearing it did
  not change the frame rate; it is kept so that the firmware starts from
  known memory.
- The sensor GPIO register `0x6613c` (bit 4) is left to the firmware. Linux
  never writes it from the host, and the firmware sets the bit itself.
  Over 150 starts each, writing it from the driver gave 2 time-outs, not
  writing it 3, and every start succeeded.
- A frame is delivered only when its meta info has the preview channel
  enabled (offset `0x10`) and status 3 (done), and the flag is cleared
  before the meta buffer goes back, so the frame address left from an
  earlier use is never matched again. Linux checks the same two fields
  (`isp4_subdev.c`).
- Ring pointers read back from the ISP must be below the ring size and on
  an entry boundary, and a response with a bad checksum is skipped. Linux
  makes the same checks (`isp4_interface.c`). Without them, a pointer read
  as `0xffffffff` (the ISP gone) would send a 64-byte write about 4 GB past
  the ring's mapping.

**Interrupts, not polling.** The service thread sleeps until the hook
wakes it, with a 100 ms timeout as a safety net. About 3.5 interrupts come
per frame (test driver: 452 for 130 frames): one per response, that is the
"frame done" and the two "command done" for the buffers given back, plus
the set-up commands.

### What the driver does not do

- It copies each frame (see the alternatives above).
- When amdgpu stops the ISP under a running stream (amdgpu detach), or a
  restart after resume fails, `video(4)` has no call to fail a running
  stream: a reader stays blocked until it closes the device or gets a
  signal.
- A GPU reset does not run the ISP's `hw_fini` or `hw_init`: the ISP
  restarts without amdisp knowing, and the stream stops without notice.
- Responses posted to the global response ring (slot 11) are not read.
  None was seen in any test.
- The IR camera (Himax HM1092) has no driver on any system.

## 5. Next steps

1. Pull request to freebsd/drm-kmod for the two commits.
2. freebsd/drm-kmod-firmware#45 (the 2025-08 `isp_4_1_1.bin`), then a
   graphics/gpu-firmware-amd-kmod bump to a tag that has it.
3. A real suspend-to-idle cycle while streaming (tested only with `devctl
   suspend`), and amdgpu detach while streaming.

## Pitfalls met on the way

`modprobe -r amd_isp4_capture` on Ubuntu also unloads the modules it depended
on that nothing else uses, here amdgpu, and amdgpu's ISP teardown then crashed
the kernel (`BUG: unable to handle page fault for address: ffffffffffffffb8`
in `isp_genpd_remove_device+0x1d`, called from `isp_v4_1_1_hw_fini`,
`amdgpu_device_fini_hw`, `amdgpu_driver_unload_kms`). Use `rmmod`, which removes
one module only. The crash is a Linux bug worth reporting separately.

A second Linux bug: after the module is reloaded, starting a stream without
first setting a format fails (`fail to get out prop`, `fail to setup output`)
and the error path then blocks forever in `isp4sd_stop_stream` (called from
`isp4sd_enable_streams`). The process is stuck in uninterruptible sleep and
the next reboot hung; a forced power off was needed. Always set the format
(`--set-fmt-video`) in the same `v4l2-ctl` call.

Reading `amdgpu_regs` from user space during a Linux capture made the ISP
lose power after 14 ms (the driver then logged `rb invalid: ...
rd=4294967295` and failed to stop the stream), so register watches on Linux
cover only the first milliseconds of a stream.

On FreeBSD, `kldload amdgpu` loads the first `amdgpu.ko` found along
`kern.module_path`. A kernel directory listed first that still holds an
older `amdgpu.ko` wins over `/boot/modules`, and the load then fails on a
symbol of the newer `drm.ko` (`link_elf_obj: symbol drm_fbdev_ttm_setup
undefined`). Load a test build by its full path.

When the build machine and the test machine have clocks a few minutes
apart, `make` on the test machine can see a freshly copied source as older
than the object built before, and skip the rebuild. Check the md5 of the
installed module against the build.

## Tested

| Configuration | Result |
|---|---|
| Ubuntu, Linux 7.0.0-43, shutter closed | 29.66 fps, black frames (brightness 2-9) |
| Ubuntu, shutter open | correct 1920x1080 NV12 picture |
| Ubuntu, 30-frame session with debug and ftrace | trace in [amd_isp/](amd_isp/) |
| Ubuntu, 5-frame session with kprobes on command send and response read | 33 commands, 38 responses (plus 38 empty ring reads), [amd_isp/linux_stream_commands.txt](amd_isp/linux_stream_commands.txt) |
| Ubuntu, 10-frame sessions with `bpftrace` reading the command ring and a meta info buffer | 17 ring entries, all checksums valid; meta info fields decoded |
| Ubuntu, 5-frame sessions with ftrace on `pinctrl_amdisp`, `i2c_designware_amdisp`, `amd_isp4`, DesignWare I2C, and `bpftrace` on GPIO sets | only AMD GPIO 85 toggles (high at start, low at stop); no I2C traffic |
| Ubuntu, activity LED: 10 s capture, then GPIO 85 driven by hand with the driver unloaded | LED on during the capture only; GPIO 85 alone (6 s high, then 3 toggles) leaves it off |
| Ubuntu, 10-frame session under `mmiotrace` after `rmmod`/`modprobe` | 768 register accesses, [amd_isp/linux_stream_mmio.txt](amd_isp/linux_stream_mmio.txt) |
| FreeBSD, test driver, 2025-02 ISP firmware | all 19 set-up commands answered; no frame, firmware reads I2C `0x50`, notification `0x00030002` code `0xe` |
| FreeBSD, test driver, 2025-08 ISP firmware | frames, correct picture; VLC and Chromium show a live picture |
| FreeBSD 16.0-CURRENT, drm-kmod master with `pr/amdisp`, 2025-08 firmware: `kldload amdisp` | `amdisp0: <AMD ISP 4.1 camera> ... on acpi0`, `handle=\_SB_.ISP1`, `/dev/video0` |
| same, 1920x1080 NV12, 2888x1808 YUYV, 640x360 YUYV | 29.75-29.86 fps each |
| same, 10 start/stop cycles of 30 frames | 30 frames every time; the last frame holds a real picture (mean Y 85, 50 zero bytes of 2073600) |
| same, 60 starts over three formats (1920x1080 NV12, 2888x1808 YUYV, 640x360 YUYV), 10 frames each | every stream OK with the right byte count; 1 start had no answer to its first command and recovered through the retry |
| same, 150 starts at 640x360, against 150 with the sensor GPIO write added | every stream OK; 3 and 2 starts recovered through the retry |
| same, `devctl suspend amdisp0` and `devctl resume amdisp0` during a 300-frame stream | stream stops and restarts, 300 of 300 frames |
| same, `kldunload amdisp` during a stream, then reload | clean detach, the reader gets `EINVAL`; next stream 29.8 fps |
| real suspend-to-idle while streaming | untested |
| amdgpu detach while streaming | untested |
| IR camera (HM1092) | untested, no driver on any system |
