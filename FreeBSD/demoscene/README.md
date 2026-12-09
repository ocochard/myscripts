# Demoscene on FreeBSD, in assembly

A *demo* (or *intro*, when it is size-limited) is a program that generates
real-time graphics and music, usually under a strict size limit such as
4 KB or 64 KB. Instead of loading images and MP3 files, everything is
computed by code: pictures from math formulas, sound from oscillators.

This directory contains two small programs for FreeBSD on x86-64 (amd64),
written in assembly without any library, not even the C library:

| Program  | Size    | What it does                                                 |
|----------|---------|--------------------------------------------------------------|
| `tone`   | ~1 KB   | Plays a short melody on the sound card                       |
| `demo`   | ~22 KB  | 10 effects (plasma, 3D orb, scroller, tunnel, rotozoomer, glenz, voxel, 3D fleet, dots, fire), techno music, 60 fps |

The goal is to understand what really happens between a program and the
operating system, with nothing hidden.

Watch it on YouTube (1080p, 60 fps, recorded with `make demo.mp4`, before
the 3D fleet was added):

[![The demo on YouTube](https://img.youtube.com/vi/Jrxtq4Ak2sw/hqdefault.jpg)](https://youtu.be/Jrxtq4Ak2sw)

## Building and running

```sh
make            # builds tone and demo
./tone          # plays 3 seconds of sound
```

`demo` takes over the screen, so it cannot run inside a graphical
session (X11 or Wayland). Switch to a text console first:

1. Press Ctrl+Alt+F1 and log in.
2. `cd` to this directory and run `./demo`. It lasts 90 seconds.
3. Press Ctrl+Alt+F9 (or whichever VT your X server uses) to get back.

Building `demo` needs the `graphics/libdrm` package, but only for its
header files: the program itself never uses the library. The scroller
font is extracted at build time from a console font of the base system,
`/usr/share/vt/fonts/terminus-b32.fnt`.

## Background: talking to the kernel without a library

### What the C library normally does for you

When a C program calls `write(fd, buf, n)`, the function `write` lives in
the C library (libc). It does very little: it puts the arguments in CPU
registers and executes one special instruction, `syscall`, which jumps
into the kernel. The kernel does the real work and returns a result.

Our programs skip libc and execute `syscall` themselves.

```mermaid
flowchart LR
    subgraph User space
        A[C program] -->|"write(fd, buf, n)"| B[libc]
        C[our assembly program]
    end
    subgraph Kernel
        D[system call handler] --> E[sound driver / GPU driver]
    end
    B -->|syscall instruction| D
    C -->|syscall instruction| D
```

### The FreeBSD calling convention for system calls

Each system call has a number (listed in `/usr/include/sys/syscall.h`).
On FreeBSD/amd64:

| Register | Role                                  |
|----------|---------------------------------------|
| `rax`    | system call number, then the result   |
| `rdi`    | 1st argument                          |
| `rsi`    | 2nd argument                          |
| `rdx`    | 3rd argument                          |
| `r10`    | 4th argument                          |
| `r8`     | 5th argument                          |
| `r9`     | 6th argument                          |

If the call fails, the kernel sets the CPU's *carry flag* and puts the
error code in `rax`. So `jc fail` ("jump if carry") right after `syscall`
is the error check. (Linux does this differently: it returns a negative
number.) On the way back, the CPU and the kernel also change other
registers: `rcx` and `r11` (used by the `syscall` instruction itself),
`rdx` (a second result, used by `fork`), and `r8`, `r9`, `r10`, which
FreeBSD sets to zero so that no kernel data leaks to the program (see
`fast_syscall` in `sys/amd64/amd64/exception.S`). Only `rbx`, `rbp`,
`rsp`, `rdi`, `rsi` and `r12` to `r15` keep their value, and even `rdi`
and `rsi` still hold the arguments we passed. So a value that must
survive a system call goes in `rbx`, `rbp`, `r12`-`r15`, or in memory.

The synthesizer in `demo` had a bug of exactly this kind: it loaded
the address of the sine table into `rsi` once, but the `write` call that
sends each chunk of sound puts the buffer address in `rsi`. From the
second chunk on, the kick drum read audio samples instead of sine values.
The fix is to reload `rsi` before each chunk.

Example: `open("/dev/dsp", O_WRONLY)` in assembly:

```asm
	lea	dsp(%rip), %rdi		# 1st argument: address of the string
	mov	$O_WRONLY, %esi		# 2nd argument: flags
	mov	$SYS_open, %eax		# system call number (5)
	syscall				# enter the kernel
	jc	fail			# carry set => error
	mov	%rax, %r12		# rax = the new file descriptor
```

### Reading the assembly (AT&T syntax)

The sources use the GNU/LLVM "AT&T" syntax. The rules you need:

- Operand order is **source, destination**: `mov %eax, %ebx` copies eax
  into ebx.
- `%` marks a register, `$` marks a constant: `mov $5, %eax` puts 5 in eax.
- `8(%rbx)` means "memory at address rbx + 8". `(%rsi,%rax,4)` means
  "memory at rsi + rax*4", which is how we index arrays of 4-byte values.
- `name(%rip)` means "the variable `name`". The address is computed
  relative to the current instruction, which works wherever the program
  is loaded.
- `lea` ("load effective address") computes an address without reading
  memory. It is also used as a cheap way to add numbers.
- Size suffixes: `movl` = 4 bytes, `movzbl` = load 1 byte and zero-extend
  it to 4 bytes. Registers `eax`, `ebx`... are the low 32 bits of `rax`,
  `rbx`...; writing a 32-bit register clears the upper 32 bits.
- Local labels such as `1:` are referenced as `1f` (next `1:` forward) or
  `1b` (previous one backward).

The files end in `.S` (capital S): the C preprocessor runs first, so
`#include` and `#define` work, which lets us use `SYS_open` instead of
the raw number 5.

### Making a valid FreeBSD executable

Executables are ELF files. An ELF header contains an "OS/ABI" byte, and
FreeBSD refuses to run an executable that is not marked as FreeBSD (it
could be a Linux program). The `Makefile` runs `brandelf -t FreeBSD` after
linking to set it. Other linker options keep the file small:

- `-nostdlib -static`: no libc, no dynamic loader.
- `-e _start`: the program starts at our `_start` label (there is no
  `main`; that is a libc convention).
- `-s`: remove the symbol table.
- `-N`: put code and data in a single segment, which avoids padding
  between segments.

Variables in the `.bss` section (big buffers) take no space in the file:
the kernel creates them filled with zeros when the program starts.

## `tone`: making sound

FreeBSD uses OSS (Open Sound System). The sound card is the file
`/dev/dsp`: you configure it with `ioctl` and then simply `write` audio
samples into it.

A *sample* is the position of the loudspeaker membrane at one instant,
here a signed 16-bit number (-32768 to 32767). At 48000 samples per
second, one second of mono sound is 96000 bytes.

```mermaid
flowchart TD
    A["open /dev/dsp"] --> B["ioctl SETFMT: 16-bit little endian"]
    B --> C["ioctl CHANNELS: 1 (mono)"]
    C --> D["ioctl SPEED: 48000 Hz"]
    D --> E["compute 6 notes into a buffer"]
    E --> F["write the buffer 4 times"]
    F --> G["exit"]
```

### A square wave

The simplest musical sound is a *square wave*: the signal stays at +A for
a while, then at -A for the same time, and repeats. The time spent on
each side is the *half period*. At 48000 samples/s, a 440 Hz note (the
"A" of a tuning fork) has a period of 48000 / 440 = 109 samples, so a
half period of about 55 samples.

```
 +A  ┌──55──┐      ┌──────┐
     │      │      │      │
  0 ─┼──────┼──────┼──────┼──
     │      │      │      │
 -A  ┘      └──55──┘      └──
```

The program keeps a countdown; each time it reaches 0 the sign flips.
The amplitude A is the number of samples left in the note, so the note
gets quieter over time (a *decay envelope*), which sounds like a plucked
string rather than a beep.

A trick used everywhere in these programs: to output either +A or -A
without an `if`, keep a mask in `edx` that is either 0 or -1 (all bits
set). Then `(A xor edx) - edx` equals A when edx = 0, and -A when
edx = -1 (this is how two's complement negation works: flip the bits,
add one).

## `demo`: graphics, vsync and music

### The big picture

```mermaid
flowchart TD
    A[build sine table] --> B["open /dev/dri/card0"]
    B --> C[find a connected screen and its resolution]
    C --> D[save the current display state]
    D --> E[create 2 image buffers and map them in memory]
    E --> F[draw first frame, show it]
    F --> G{fork}
    G -->|child| M[music loop: synthesize + write to /dev/dsp]
    G -->|parent| H{90 s elapsed?}
    H -->|no| I["draw the scene for time t in the hidden buffer"]
    I --> J[ask for a page flip at next vblank]
    J --> K[wait for the flip-done event]
    K --> H
    H -->|yes| L[kill child, restore display, exit]
```

### How Linux/FreeBSD see a screen: DRM/KMS

The GPU driver (here `amdgpu`, from the `drm-kmod` package) exposes the
display through the file `/dev/dri/card0`. KMS (Kernel Mode Setting)
describes the display hardware as a chain of objects, each with a
numeric ID:

```mermaid
flowchart LR
    DB["dumb buffer<br/>(pixels in memory)"] --> FB["framebuffer<br/>(buffer + format)"]
    FB --> CRTC["CRTC<br/>(scans the image out,<br/>line by line, 60 times/s)"]
    CRTC --> ENC[encoder<br/>HDMI, DP...]
    ENC --> CON["connector<br/>(the physical port<br/>a monitor is plugged in)"]
```

- A **connector** is a physical port. We ask each one whether a monitor
  is connected, and which *modes* (resolution + refresh rate) it
  supports. The first mode is the preferred one.
- A **CRTC** (historical name: Cathode Ray Tube Controller) reads an
  image from memory and sends it to the screen, line by line.
- A **dumb buffer** is a plain block of memory that the CPU can draw in.
  "Dumb" because the GPU does not compute anything in it; we write every
  pixel ourselves.
- A **framebuffer** wraps a buffer with its width, height and pixel
  format so the CRTC can display it.

Each step is an `ioctl` on `/dev/dri/card0` with a C structure as
argument. The program fills the structure in memory, passes its address,
and the kernel fills in the answers:

| Step | ioctl              | Input we give                    | Answer we use            |
|------|--------------------|----------------------------------|--------------------------|
| 2    | `GETRESOURCES`     | arrays to fill                   | connector and CRTC IDs   |
| 5    | `GETCONNECTOR`     | connector ID, array for modes    | connected? modes         |
| 6    | `GETENCODER`       | encoder ID                       | the CRTC driving it      |
| 7    | `GETCRTC`          | CRTC ID                          | current state (to restore) |
| 9    | `CREATE_DUMB`      | width, height, 32 bits/pixel     | handle, pitch, size      |
| 10   | `ADDFB`            | handle, size, format             | framebuffer ID           |
| 11   | `MAP_DUMB`         | handle                           | offset for `mmap`        |
| 13   | `SETCRTC`          | CRTC, framebuffer, connector, mode | (display switches)     |
| 15   | `PAGE_FLIP`        | CRTC, framebuffer, "send event"  | (flip at next vblank)    |

Steps 18 and 19 are not ioctls but the two `mmap` calls that allocate
memory for the tunnel tables and the 8-bit picture of the later scenes.

The numbers in the first column are also the program's **exit status**
when that step fails (see the `try` and `drm` macros at the top of
`demo.S`). For example `./demo; echo $?` printing `13` means
`SETCRTC` was refused, usually because X still owns the display.

### Where the structure layouts come from

The kernel expects the exact C structure layout (field offsets in bytes).
Copying them by hand would be error-prone, so `drmdefs.c` is a small C
program that prints them using `offsetof()` and `sizeof()` on the real
headers. The `Makefile` runs it to generate `drmdefs.h`, which the
assembly includes. For example:

```c
#define drm_mode_create_dumb_pitch   20
```

lets the assembly write `dumb+drm_mode_create_dumb_pitch(%rip)` to read
the `pitch` field of the structure stored at `dumb`.

### Drawing pixels: memory mapping

`mmap` makes the buffer appear in the program's memory. From then on,
drawing is just writing 4-byte values to memory, one per pixel, in the
format `0x00RRGGBB`. Pixel (x, y) is at:

```
address = buffer + y * pitch + x * 4
```

The *pitch* (bytes per line) is given by the kernel and can be larger
than `width * 4`, because hardware sometimes needs aligned lines.

### Vsync with double buffering

The screen reads the image 60 times per second, from top to bottom. If
we draw into the image *while* it is being displayed, the top of the
screen shows the new frame and the bottom the old one: this is called
*tearing*.

The fix is to have two buffers. One is on screen (*front*), the other is
hidden (*back*). We draw in the back buffer, then ask the kernel to swap
them (*page flip*) during the *vertical blank* (vblank), the short pause
between two screen refreshes. The kernel sends an event on
`/dev/dri/card0` when the flip is done; a blocking `read` waits for it.

```mermaid
sequenceDiagram
    participant P as demo
    participant K as kernel (DRM)
    participant S as screen
    Note over S: shows buffer 0
    P->>P: draw frame in buffer 1
    P->>K: PAGE_FLIP(buffer 1, event)
    P->>K: read() (blocks)
    S-->>K: vertical blank
    K->>S: switch to buffer 1
    K-->>P: flip-complete event
    Note over P: buffer 0 is now hidden: draw there
    P->>P: draw frame in buffer 0
    P->>K: PAGE_FLIP(buffer 0, event)
```

Side effect: the program waits most of the time instead of drawing as
fast as possible. It runs at exactly the monitor's refresh rate and uses
little CPU (about 2 s of CPU for a 15 s run on a Ryzen 7 7735HS, at
1920x1080).

### The plasma effect

A plasma is a sum of sine waves, turned into colors.

**Sine table.** Computing `sin()` for each of two million pixels per
frame would be slow, so the program computes 256 values once at start
(with the x87 floating-point `fsin` instruction) and stores them as
bytes:

```
sintab[i] = 128 + 127 * sin(2 * pi * i / 256)      (0..255)
```

A full circle is 256 steps, so an angle is just a byte: adding angles
and wrapping around at 256 is done for free by keeping only the low 8
bits (`movzbl %al, %eax`).

**Sum of waves.** For each pixel, with `t` the time in milliseconds and
`S` the sine table:

```
v = S[x/4 + t/16]                 vertical stripes moving sideways
  + S[y/4 + t/32]                 horizontal stripes moving down
  + S[(x+y)/8 - t/16]             diagonal stripes
  + S[S[x/8 - t/32] + S[y/8 + t/64]]   a sine of sines: the wobbly blobs
```

Each term is 0..255, so `v` is 0..1020, and `v / 4` is 0..255. Divisions
by powers of two are shifts (`shr`), which are much cheaper than `div`.

**Palette.** `v / 4` is not a color yet; it is an index into a table of
256 colors. The palette is recomputed each frame with red, green and
blue following sine waves of different speeds, so colors cycle even
where `v` does not change:

```mermaid
flowchart LR
    XY["pixel (x, y), time t"] --> V["v = sum of 4 sines (0..1020)"]
    V --> I["index = v / 4 (0..255)"]
    I --> PAL["palette[index]"]
    PAL --> PX["0x00RRGGBB written to the buffer"]
```

**Speed.** Terms that depend only on `x` are computed once per frame into
two tables (`xa`, `xb`), terms that depend only on `y` once per line, so
the innermost loop (`pixloop`) only does table lookups, additions and one
memory write.

### The bouncing FreeBSD orb

On top of the plasma, the program draws the FreeBSD logo, the red orb
with two horns, as a 3D object that rocks from side to side and bounces
in time with the music. (The FreeBSD logo is a trademark of the FreeBSD
Foundation; it is used here for a non-commercial, educational demo.)

**A model made of spheres.** Real 3D engines use triangles, which needs
a lot of code. A sphere is much simpler: seen from the front, it covers
a disc on the screen, and for each pixel of that disc we can compute the
surface directly. So the orb is built only from spheres:

- the body is one sphere of radius 1;
- each horn is a chain of 48 small spheres along a curve, getting
  thinner toward the tip. They overlap so much that the chain looks like
  one smooth, curved cone.

```mermaid
flowchart LR
    subgraph "model (built once, mkorb)"
        B["body: 1 sphere"]
        H["2 horns: 2 x 48 spheres<br/>along P(u) = B + uD + u²C"]
    end
    subgraph "every frame (orb)"
        R["rotate around<br/>the vertical axis"] --> P["project to the screen<br/>(x, y scaled by radius)"]
        P --> D["for each pixel of each disc:<br/>depth and normal"]
        D --> Z{"nearer than<br/>zbuf?"}
        Z -->|yes| S["shade: red + light<br/>write pixel, update zbuf"]
    end
    B --> R
    H --> R
```

The horn curve is `P(u) = B + u·D + u²·C` for `u` from 0 to 1: `B` is the
base on the upper body, `D` points outward, and `C` (multiplied by `u²`,
so it matters more near the tip) curls the tip upward. The left horn is
the right one with `x` negated. `mkorb` computes all 97 spheres at start
with *packed* SSE instructions: one 128-bit register holds the 4 floats
`(x, y, z, radius)` and `mulps`/`addps` compute all 4 at once.

**Rotation.** To make the orb rock, each sphere centre is rotated around
the vertical (y) axis by an angle `a` that swings back and forth:

```
x' = x·cos(a) + z·sin(a)
z' = z·cos(a) - x·sin(a)        (y does not change)
```

**Drawing a sphere (an "impostor").** The projected sphere has a centre
`(cx, cy)` and a radius `r` in pixels. For a pixel `(x, y)` in the
square around it:

```
nx = (x - cx) / r,   ny = (cy - y) / r      (screen y goes down)
if nx² + ny² >= 1: the pixel is outside the disc
nz = sqrt(1 - nx² - ny²)
```

`(nx, ny, nz)` is the *normal*: the direction the surface faces at that
pixel, which is all the lighting needs. `nz` also tells how far the
surface sticks out toward us, so the depth of that point is
`z_centre + radius · nz`.

**Depth buffer.** Where a horn enters the body, some pixels belong to
both. The *depth buffer* (`zbuf`) stores, for each pixel, the depth of
the nearest surface drawn so far. A new pixel is written only if it is
nearer; that way spheres hide each other correctly whatever order they
are drawn in. It only covers a square around the orb, and is reset to
minus infinity each frame.

**Lighting.** The colour of a pixel combines three effects:

| Effect     | Formula                      | Looks like                          |
|------------|------------------------------|-------------------------------------|
| diffuse    | `max(0, n · L)`              | bright side facing the light        |
| specular   | `max(0, n · H)^32`           | small shiny white spot              |
| rim        | `(1 - nz)²`, left side only  | white glassy edge, as in the logo   |

`L` is the direction of the light (upper left, in front), `H` is half-way
between `L` and the direction of the viewer, and `n · L` is the dot
product `nx·Lx + ny·Ly + nz·Lz`: 1 when the surface faces the light, 0
when it is side-on. Raising a number between 0 and 1 to the power 32
(five squarings) keeps only values very close to 1, which makes the
highlight small and sharp.

Blue, green and red are computed together in one SSE register, then
`cvtps2dq`, `packssdw` and `packuswb` convert the 4 floats to 4 bytes.
The last one *saturates*: anything above 255 becomes 255, so no `if` is
needed to keep colours in range.

**Bouncing.** The height follows a parabola, `h = 4p(1 - p)` where `p`
goes from 0 to 1 during one bounce: 0 on the floor, 1 at the top, and
the orb slows down near the top like a thrown ball. One bounce lasts two
beats of the music (937.5 ms), so the orb lands on every other kick
drum. Meanwhile it drifts left and right with a slow sine.

**Squash, like a rubber ball.** Around each landing, while `h < 0.15`,
the orb is considered in contact with the floor and gets squashed by
`s = (0.15 - h) / 0.15`, which grows from 0 to 1 at the impact and back
to 0: its height is multiplied by `1 - 0.3s` and its width by
`1 + 0.15s` (roughly keeping its volume). The flight height uses
`(h - 0.15) / 0.15`, clamped at 0, so the orb touches the floor exactly
when the squash starts, and its centre is lowered so its bottom stays
on the floor. In practice the contact lasts about 75 ms, 4 or 5 frames.

Squashing is done at projection time: every sphere gets a horizontal
radius and a vertical radius, so it is drawn as an ellipse, and its
centre offset from the orb centre is scaled the same way. The normal is
still computed as for a sphere, which is not exactly right for an
ellipse but invisible for such a small, quick deformation.

**Shadow.** An ellipse on the floor, smaller when the orb is high. It is
drawn with *dithering*: every other pixel, in a checkerboard pattern, is
set to black, which the eye sees as 50% darker. A real 50% darkening
would need to read each pixel back from the framebuffer first, and
reading graphics memory from the CPU is very slow (it is mapped
*write-combined*: writes are batched and fast, reads are not cached).

**Cost.** At 1920x1080, plasma plus orb take about 5 ms per frame, a
third of the 16.7 ms available at 60 Hz (measured: 4.4 s of CPU time for
a 15 s run, 901 page flips).

### Timeline: the scenes

A bar of music lasts 1875 ms (16 steps). All the times of the demo are
whole bars, so every change falls on the music, and the music changes
with the scenes too (see the song structure in the synthesizer section):

| Time (s)      | Bars  | On screen                                              |
|---------------|-------|--------------------------------------------------------|
| 0 - 22.5      | 0-11  | plasma + bouncing orb                                  |
| 22.5 - 24.4   | 12    | a tunnel opens from its centre over the plasma (iris)  |
| 24.4 - 33.75  | 13-17 | tunnel alone, flash on each bar                        |
| 33.75 - 41.25 | 18-21 | rotozoomer                                             |
| 41.25 - 48.75 | 22-25 | glenz vectors                                          |
| 48.75 - 60    | 26-31 | voxel landscape                                        |
| 60 - 71.25    | 32-37 | 3D fleet                                               |
| 71.25 - 82.5  | 38-43 | dot morph                                              |
| 82.5 - 90     | 44-47 | fire, then the screen switches off like an old CRT     |
| 0 - about 25  |       | sine scroller with the greetings, high, on top          |
| 33.75 - about 67 | 18-35 | second scroller about the effects, low, on top     |

```mermaid
gantt
    dateFormat X
    axisFormat %s
    section Scenes
    plasma + orb      :0, 12
    tunnel            :12, 18
    rotozoomer        :18, 22
    glenz             :22, 26
    voxel             :26, 32
    fleet             :32, 38
    dots              :38, 44
    fire              :44, 48
    section Music
    full              :0, 18
    + fast hi-hats    :18, 22
    breakdown, Dm Bb F C :22, 26
    full, Dm Bb F C   :26, 32
    + fast hi-hats    :32, 38
    full              :38, 44
    no hi-hat, fade out :44, 48
```

(The scale is in bars.) Each scene arrives through a transition, see
below. `scene` picks what to draw for time `t`. Every
effect is computed from `t` alone, never from the previous frame, except
the fire, which replays its steps from a fixed starting point (see the
fire section): either way a given `t` always gives the same picture.
That is what lets the test build jump straight to any moment
(`DUMP_T0`).

### The sine scroller

A *scroller* is text moving across the screen, the classic way for a
demo to send greetings to other groups. A *sine* scroller also waves up
and down.

There are two: the greetings (`text`) from the start, high on the
screen in red and white, and a second one about the effects (`text2`)
from the rotozoomer on, low on the screen in yellow and white. `scroll`
sets the text, start time, height and colours of each, and calls the
same drawing routine, `scroller`, for both.

**The font.** The letters come from `terminus-b32.fnt`, one of the console
fonts of FreeBSD. `mkfont.c` reads that file at build time and writes
`font.h`, which `demo.S` includes: for each character from space
(ASCII 32) to `_` (ASCII 95), 32 rows of 16 bits, one bit per pixel. So
the font covers digits, upper case letters and punctuation, and costs
64 × 32 × 2 = 4 KB.

```
'A', rows 6 to 17:
....########....
...##########...
..###......###..
..##........##..
     ...
..############..
```

**Scaling.** Each font pixel becomes a `scl` × `scl` square, with
`scl = height / 360`: 3 at 1080p, 2 at 720p. The text moves left by
`t × scl / 6` pixels, so it always scrolls at about 10 characters per
second, whatever the resolution.

**Drawing column by column.** For each screen column `x`:

```mermaid
flowchart LR
    A["X = x + t·scl/6 - width<br/>(position in the text)"] --> B["character = text[X / (16 scl)]<br/>glyph column = (X mod 16 scl) / scl"]
    B --> C["top = h/5 + wave(x, t)"]
    C --> D["for each of the 32 glyph rows:<br/>bit set? draw scl pixels"]
```

The wave moves each column up or down by a sine of `x` and `t`. Because
it changes from one column to the next, the letters bend, they are not
just moved as blocks.

**Colors and shadow.** Each glyph row has its own color, computed per
frame in `rowcol` (red or yellow, with white bands that move down the
letters). Each
pixel also gets a black shadow 2 `scl` pixels below and to the right,
written *before* the pixel itself. The columns are drawn left to right,
so the shadow of column `x` lands on column `x + 2 scl` before that
column's own letters are drawn: letters always cover shadows, without
any test.

### The tunnel

You fly through a pipe whose wall is covered by a texture. Seen from
inside, a pixel at distance `d` from the centre of the screen and at
angle `a` looks at the wall at depth proportional to `1/d`: the far end
of the pipe is the centre. So the texture coordinates of a pixel are:

```
u = a × 512 / π       around the pipe (the texture repeats 4 times)
v = 32 × height / 2d  along the pipe
```

Moving forward is adding the time to `v`, turning is adding it to `u`.

**Lookup tables.** `atan2` and a division per pixel per frame would be
slow, but `u` and `v` depend only on the pixel position, never on time.
So `mktunnel` computes them once at startup (with the x87 `fpatan`
instruction for the angle) into a table holding 4 bytes per pixel:

| Byte  | Content                                                   |
|-------|-----------------------------------------------------------|
| 0     | `u`                                                       |
| 1     | `v`                                                       |
| 2     | shade: brightness 0 to 32, darker toward the centre       |
| 3     | `dq`: the distance itself (0 to 255), used by the iris     |

Each frame, a pixel then costs a few additions and three memory reads:
the table entry, the texel `tex[v + vt][u + ut]`, and its color at that
shade. About 1 ms per frame at 1280x720 (test build).

The table is `h/8` larger than the screen on each side. Each frame reads
a screen-sized window at an offset that follows two slow sines, so the
centre of the tunnel sways. Its size depends on the screen, so it is
allocated with `mmap` (anonymous memory, the same call `malloc` uses).

**The texture** is the classic `u xor v`: 256 × 256 values that repeat
seamlessly, with large and small squares. Each value indexes a palette of
256 colors from dark blue to white.

**Shades.** `spal` holds the 256 colors at 64 brightness levels: level 0
is black, 32 the color itself, 63 nearly white. Each frame, `shmap`
shifts the level of every pixel at once, for
a flash on each bar (the first one to white), fading in about 200 ms.

**The iris.** During bar 12 the tunnel is drawn on top of the plasma, but
only for pixels whose distance `dq` is below a radius that grows with
time; a thin white ring marks the edge. Pixels outside keep the plasma.

### Palettes and fades

Some transitions fade a scene to black.
Changing the brightness of 2 million pixels each frame would cost time,
so the later scenes draw *colour numbers* instead of colours: one byte
per pixel in `ibuf`, an index into a 256-entry palette. Then:

- `fadelvl` gives the brightness level: 32 is normal, lower while a
  transition fades the scene out (`xlvl`),
- `lvlpal` computes the 256 colours of the palette at that level into
  `curpal` (the same `spch` blending as the tunnel shades),
- `blit8` copies `ibuf` to the screen, replacing each byte by its colour.

So a fade costs 256 colour computations, whatever the resolution. This is how most PC demos of the early 90s worked: the VGA
card itself displayed 256-colour pictures through a palette.

```mermaid
flowchart LR
    A["effect draws<br/>colour numbers<br/>into ibuf"] --> C["blit8:<br/>screen = curpal[ibuf]"]
    B["base palette<br/>(gpal, vpal, dpal, fpal)"] --> L["lvlpal at level<br/>from fadelvl"] --> C
```

### Transitions

Each scene does not just cut to the next one: during the first bar of a
scene, the previous one keeps playing underneath, and the new one shows
through a shape that grows with the progress `p` of the transition (0 to
1 over the bar):

| From => to          | How the new scene appears                                            |
|---------------------|----------------------------------------------------------------------|
| plasma => tunnel    | iris: a circle opening from the tunnel's centre, with a white rim    |
| tunnel => rotozoomer| at the far end of the tunnel: a circle around its centre, radius growing as p², while the tiles come from far away (zoom × (1 + 4 (1 - p)²)) |
| rotozoomer => glenz | venetian blinds: in each of 12 bands, the first p × band rows        |
| glenz => voxel      | the landscape wipes up from the bottom, fast at first                |
| voxel => fleet      | the landscape fades to black, the ships and stars appear over it, as if taking off into space |
| fleet => dots       | a circle opening from the centre of the screen                       |
| dots => fire        | the dots fade out, the flames rise over them                         |
| fire => the end     | the screen switches off like an old CRT television, see the fire section |

The shapes are described by a *reveal mask*: for each screen row,
`mspan` returns the columns where the new scene is drawn (a circle gives
`centre ± sqrt(r² - dy²)`, blinds give the whole row or nothing). The
last loop of each scene, the one writing to the screen (`blit8`, the
rotozoomer, the fire), only covers those columns. For the last two, the
new scene is drawn over the old one but skips its black pixels (`mskip`),
while the old scene's palette fades out.

```mermaid
sequenceDiagram
    participant S as scene (one frame during a transition)
    participant A as old scene
    participant B as new scene
    S->>A: draw it all, maybe darker (xlvl)
    S->>S: set the mask for progress p
    S->>B: draw it, only inside the mask
    S->>S: scroller on top
```

This is also why the fire has its own buffer (`fbufp`): during its
transition the dots still use `ibuf`.

### Rotozoomer

A *rotozoomer* covers the screen with a repeated picture (a *tile*),
rotated and zoomed. Here the tile is 256 × 256 pixels: a checkerboard
with a bouncing orb in it. The orb is drawn by the same `orb` routine as
in the first scene: `roto` temporarily sets the screen size to 256 × 256
and the drawing address to the tile, calls `orb`, and puts them back.

For a screen pixel, the matching tile point is the pixel position,
rotated by an angle `a` and scaled by a zoom factor. Computing that with
a rotation per pixel would be slow, but it is a linear function: one
pixel to the right always moves by the same step in the tile, and one
row down by another step:

```
right: (du, dv) = zoom × ( cos a, sin a)
down:            zoom × (-sin a, cos a)
```

So each pixel costs two additions. The positions are kept in *16.16
fixed point*: an integer that stands for a number times 65536, so the
top 16 bits are the integer part (the tile column or row) and the bottom
16 bits the fraction. The integer part is used modulo 256 (`and $0xff`),
which repeats the tile in every direction for free.

### Glenz vectors

*Glenz* (German for shine, gloss) vectors are 3D objects made of
see-through coloured glass, a favourite of Amiga and PC demos. Here the
object is a cube whose faces are low pyramids, each cut into 4
triangles, coloured alternately white and red: 24 triangles.

**3D to 2D.** Each frame, the 14 corners are rotated (`rotp`: around the
x axis, then the y axis), moved 5 units in front of the eye, and
projected with perspective: `x = cx + X·f / Z`, so farther points get
closer to the centre of the screen.

**Front or back?** A triangle's *normal* `n` (the cross product of two
of its edges) points out of the object. The triangle faces the eye when
`n` points toward it, that is when `n · A < 0` for a corner `A` (the
eye is at the origin). For the front faces, `n` also gives the lighting:
the cosine between `n` and the light direction.

**Transparency without reading pixels.** Through the glass you see one
back face and one front face at every pixel of the object (the object is
convex). So the byte of each pixel stores both:

| Bits | Content                                                  |
|------|----------------------------------------------------------|
| 0-1  | back face colour (1 or 2), written first                 |
| 2-5  | front face lighting (0-15)                               |
| 6    | front face colour (0 or 1), bits 2-6 OR-ed on top        |
| 7    | set only for the background (a vertical gradient)        |

The palette `gpal`, computed once at startup, gives each combination its
mixed colour: 5/8 of the lit front face plus 3/8 of the back face.

**Filling a triangle** (`tri`): sort the 3 corners from top to bottom.
Each row between the top and bottom corners is a horizontal span between
the long edge (top to bottom) and one of the two short edges. A pixel is
filled when its centre is inside, so two triangles sharing an edge never
overlap or leave a gap.

### Voxel landscape

A flight over mountains, drawn like in early-90s flight games. The
terrain is two 256 × 256 maps built at startup:

- `hmap`, the height of each point: *value noise*, random values on a
  grid smoothly blended between grid points, summed over 4 grid sizes
  (64, 32, 16 and 8 points, each half as high as the previous): big hills
  with smaller bumps on them. Below a level, the ground is flat water.
- `cmap`, the colour: water, grass, rock or snow depending on the height,
  lit by the slope (brighter where the ground faces the light).

Drawing works one screen column at a time, from the camera outward:

```mermaid
flowchart TD
    A["column x: ray direction<br/>forward + k × right"] --> B["step z = 1, 1.5, ... up to 600"]
    B --> C["map point under the ray at depth z"]
    C --> D["screen y = horizon + (camera height - height) × ky / z"]
    D --> E{"y above what is<br/>already drawn?"}
    E -->|yes| F["fill the column from y down<br/>to the previous top"]
    E -->|no| G[hidden by nearer ground]
    F --> B
    G --> B
```

Near points are drawn first and only what sticks out above them is added
later, so nothing is drawn twice and no depth buffer is needed. Steps get
longer with distance, where details are smaller than a pixel anyway. Far
steps use fog bands: the colour number is `band × 32 + colour`, and the
palette fades each band toward the haze colour. The last band (224-255)
is the sky gradient.

The camera flies along x and weaves left and right; its heading follows
its path, using the angle of its velocity (`fpatan`, the x87 arc
tangent).

### 3D fleet

Seven delta-wing fighters fly in a V formation through a field of
stars, while the camera turns around them: first from the front, then
from the side and behind. They arrive from behind the camera at the
start, and jump away in the last bar.

**The ship** is 7 points and 10 triangles: the nose, two wing tips, a
top and a bottom point, the tail, and a fin. Each triangle has a
*material*: white hull on top, dark underside, red fin, dim orange
engine at the back.

```
        fin
         |
  wing --+-- wing        seen from above, nose pointing down:
     \   |   /           a flat arrow with a small cockpit ridge
      \  |  /
       \ | /
        nose
```

**Placing it.** Each point is turned by the ship's bank angle (a
rotation around its own nose axis, which swings gently), moved to its
place in the formation (with a little bobbing up and down), then turned
by the camera (`rotp`) and projected like the glenz object.

**Hidden surfaces with the painter's algorithm.** The glenz object was
see-through, so drawing order did not matter. Solid ships must hide what
is behind them. Two simple rules do it here:

1. *back-face culling*: a triangle whose normal points away from the
   eye is on the far side of its ship, so it is skipped (about half of
   them),
2. the remaining triangles are *sorted by depth* (the sum of the z of
   their 3 points) and drawn from far to near, so nearer ones paint over
   farther ones, like a painter adding the foreground last.

The second rule can fail for triangles that cross each other, which is
why real 3D engines use a depth buffer (as the orb does), but for small
separate ships it is good enough, and cheap: 70 triangles to sort.

**Flat shading.** Each triangle gets one colour: its material, at a
brightness from the angle between its normal and the light. The palette
`kpal` holds 32 brightness levels for each material, so the colour
number is `material × 32 + brightness`.

**Stars** are 400 points with fixed x and y in the formation's frame,
and a z that moves back at 30 units per second and wraps around every 80
units: the fleet seems to fly forward. They are turned by the same
camera, so they move correctly with it.

### Dot morph

2048 points take three shapes, all built at startup:

- a sphere: points on a spiral from pole to pole, each turned by the
  *golden angle* (2.39996 rad) from the previous one, which spreads them
  evenly,
- a torus (a ring): 64 circles of 32 points,
- the word FREEBSD: the lit pixels of the scroller font, in 3 layers.

Because every shape has the same number of points, point `i` of one
shape can slide to point `i` of the next: `p = a + (b - a) × s`, where
`s` goes from 0 to 1 along the smooth curve `s²(3 - 2s)` (it starts and
ends slowly). The sphere and torus spin; the word only sways. Each point
is projected like the glenz corners and drawn as a small square,
brighter when nearer, keeping the brightest value where squares overlap.

### Fire

The classic demo fire, ending the demo with the FreeBSD motto, *The
Power To Serve*. The fire is a grid of heat values (0-255), one per
k × k block of pixels (k = 4 at 1080p). At each step:

1. every cell takes the average of the 4 cells below it, minus a random
   0 to 7: heat rises, spreads sideways a little and cools unevenly,
   which makes the flames flicker,
2. two hidden rows at the bottom get random hot spots (the fuel), during
   the first two bars only,
3. the cells under the letters are set to full heat: the letters burn.

The palette `fpal` turns heat into colour: black, red, orange, yellow,
and white only for full heat, so the letters stay readable inside their
own flames.

**The end: switching off.** Old CRT televisions did not go black at once:
the picture collapsed to a bright horizontal line, then to a dot that
faded away. The fire grid is drawn scaled into a rectangle centred on
the screen, black around it (16.16 fixed-point steps, like the
rotozoomer), and in the last 1.75 s the rectangle and the palette follow
that sequence:

| From the end (s) | Rectangle                                  | Palette                       |
|------------------|--------------------------------------------|-------------------------------|
| -1.75 to -1.25   | full width, height h (1 - p)²              | brighter, to white (level 63) |
| -1.25 to -0.85   | one line high, width w (1 - p)²            | all white                     |
| -0.85 to 0       | a dot, 3 line widths square                | all one grey, white to black  |

Unlike the other effects, the fire depends on its previous state. To
still get the same picture for a given `t`, it runs at a fixed 62.5
steps per second from a fixed random seed: each frame runs the steps
needed to catch up with `t`.

### Music in a second process

Producing sound and drawing frames must happen at the same time, but
writing to `/dev/dsp` blocks until the sound card has room. The simplest
solution is to split the program in two with `fork`: the kernel makes an
identical copy of the process. `fork` returns 0 in the copy (the
*child*) and the child's process ID in the original (the *parent*).

```mermaid
sequenceDiagram
    participant P as parent (video)
    participant C as child (music)
    participant A as /dev/dsp
    P->>C: fork()
    loop every 117 ms of music (one 16th note)
        C->>C: synthesize 5625 samples
        C->>A: write() (blocks while the card is busy)
    end
    loop every frame
        P->>P: draw + page flip
    end
    P->>C: kill(SIGKILL) at the end
```

If `/dev/dsp` cannot be opened, the child exits and the demo continues
in silence.

### The synthesizer

The music is in a techno style. The song is a loop of 4 bars over the
chords A minor, F, C, G (or D minor, B flat, F, C in some sections), at
128 beats per minute. Each bar has 4 beats,
and each beat has 4 *steps* (sixteenth notes): 60 / 128 / 4 = 117 ms, or
5625 samples. The position of the step inside its beat (`step % 4`)
decides which instruments play, and they are mixed by adding their
samples:

| Position in beat | 0 (on the beat) | 1         | 2 (off-beat)    | 3                 |
|------------------|-----------------|-----------|-----------------|-------------------|
| kick drum        | starts          | rings out |                 |                   |
| bass             |                 |           | root            | root, octave up   |
| hi-hat           |                 |           | yes             |                   |
| lead arpeggio    | yes             | yes       | yes             | yes               |

| Instrument | Waveform                | Notes                                   | Envelope                 |
|------------|-------------------------|-----------------------------------------|--------------------------|
| kick drum  | sine                    | starts at 180 Hz, falls fast to 55 Hz   | loud, exponential, ~200 ms |
| bass       | sawtooth + sine "sub"   | chord root, two octaves down (A = 55 Hz) | plucked: decays over the step |
| hi-hat     | white noise             |                                         | 31 ms decay              |
| lead       | square                  | chord note `step % 4`, one octave up    | quiet, decays over the step |

**Song structure.** The table `song` has one byte per bar saying which
instruments play (`M_KICK`, `M_BASS`, `M_HAT`, `M_HAT16` for a hi-hat on
every step, `M_LEAD`) and which chords (`M_CHB`). That is how the music
follows the scenes: faster hi-hats for the rotozoomer, a breakdown with
no drums and new chords for the glenz vectors, everything back for the
voxel flight, fast hi-hats again for the fleet, and no hi-hat for the
fire.

**Fade out.** During the last 2 bars, each sample is multiplied by a
gain `g` that goes down from 1 to 0, squared: `g²` (in `mmix`). Our ears
hear loudness roughly on a logarithmic scale, so a straight line from 1
to 0 would seem to stay loud and then drop at the very end; the square
makes the fade sound more even. Measured on the test build: -9.8 dBFS
(RMS) before, then -11.6, -16.9, -25.0 and -38.9 dBFS over the four
half bars, and exact silence at the end.

The kick "on every beat" (four-on-the-floor) and the bass on the
off-beat are the backbone of most techno and house music. Keeping the
bass silent while the kick rings avoids two low sounds fighting each
other; producers get the same effect with "sidechain compression".

The kick's state (pitch, phase, volume) is kept in memory between chunks
because it lasts longer than one step, and system calls happen between
steps.

**Phase accumulators.** Instead of counting half periods as in `tone`,
each oscillator keeps a 32-bit *phase* that represents one full cycle
from 0 to 2^32. Each sample, it adds an increment:

```
increment = frequency * 2^32 / 48000
```

The 32-bit addition wraps around automatically at the end of each
cycle. Then:

- the top bit of the phase (`sar $31`) is 0 for the first half of the
  cycle and 1 for the second half: that is a square wave;
- the top 8 bits (`shr $24`) are an angle for the sine table: a sine wave;
- the phase read as a *signed* number goes from -2^31 up to 2^31 - 1 and
  then jumps back: that is a sawtooth wave (`sar $19` scales it down to
  -4096..4095). A sawtooth contains many harmonics, so it sounds
  "fatter" than a sine; the sine sub-oscillator at the same pitch adds
  weight in the lowest frequencies.

The hi-hat uses *noise*: random numbers from a linear congruential
generator (`x = x * 1103515245 + 12345`, the classic C `rand()`
formula). Random samples contain all frequencies at once, which sounds
like "tss".

Changing octave is just multiplying or dividing the increment by 2
(`shl $1`, `shr $2`). The kick drum lowers its own increment by 1/1024 at
each sample until it reaches 55 Hz, which makes the "boom" pitch drop.
Its volume is multiplied by 1 - 1/4096 at each sample, an *exponential
decay* like a real drum: it loses 12 dB per step and is about 24 dB
quieter after two steps (234 ms).

**Saturation.** Headphones and small speakers reproduce 50 Hz poorly,
and our ears are not very sensitive there either. Techno producers make
the kick and bass louder and more audible by *saturating* them: loud
samples are bent toward the maximum instead of growing further. That
adds harmonics (2x, 3x the frequency) that the ear hears well, and the
brain fills in the low fundamental. The program uses a smooth curve
(a "soft clipper"), with x clamped to -32767..32767:

```
y = (3x - x^3 / 2^30) / 2
```

For small x, y is about 1.5x; as x approaches 32768, y flattens out at
32768 with no sharp corner (a sharp corner would sound harsh). The kick
is driven to about 46700 before the curve, so its peaks are always
rounded. The result is scaled by 3/4 and then the hi-hat and lead are
added, so the total stays under the 16-bit limit of 32767.

```mermaid
flowchart LR
    K[kick] --> S1(("+"))
    B[bass] --> S1
    S1 --> SAT["soft clip<br/>then x 3/4"]
    SAT --> S2(("+"))
    H[hi-hat] --> S2
    L[lead] --> S2
    S2 --> OUT["16-bit sample"]
```

**Checking the result.** `make demo-audio.raw` builds a test version
of `demo` (assembled with `-DDUMP_AUDIO`) that skips the video and
writes the music to the file `demo-audio.raw` (48 kHz, signed 16-bit,
mono) instead of the sound card. This lets you measure what the program
really produces, for example its peak level and how its energy is spread
across frequencies, with any audio tool or a few lines of Python and
NumPy. For the current version: peak -2 dBFS (decibels below the maximum
value), average (RMS) level -9.9 dBFS, and 86% of the energy below
120 Hz.

## Test builds

Two test versions of `demo` let you check its output without a
screen or sound card. They are built from the same source with a
preprocessor flag that adds a few lines at the start of the program:

- `make demo-audio.raw` (`-DDUMP_AUDIO`) writes the 90 s of music to
  a file, see the synthesizer section.
- `make demo-frames.raw` (`-DDUMP_FRAMES`) draws 8 frames at
  1280x720, 117 ms apart, into memory instead of the screen and writes
  them to a file. `DUMP_FLAGS` can change the number of frames
  (`DUMP_N`), the time between them (`DUMP_DT`, 12 to see the squash
  frame by frame) and the time of the first one (`DUMP_T0`), for
  example 4 frames of the voxel flight, 1.7 s apart. To turn them into
  images:

  ```sh
  rm -f demo-frames.raw
  make demo-frames.raw DUMP_FLAGS="-DDUMP_T0=49500 -DDUMP_N=4 -DDUMP_DT=1700"
  magick -size 1280x720 -depth 8 bgra:demo-frames.raw -alpha off frame-%d.png
  ```

### The demo as a video file

`make demo.mp4` renders the whole demo offline into a video file, for
example to share it or watch it on a machine without FreeBSD (this is
how the [YouTube video](https://youtu.be/Jrxtq4Ak2sw) was made):
1920x1080 at 60 frames per second, H.264 video and AAC audio (it needs
the `multimedia/ffmpeg` package). It takes about a minute on a Ryzen 7
7735HS and gives a file of about 180 MB.

It combines the two test builds above:

```mermaid
flowchart LR
    A["demo-audio<br/>(-DDUMP_AUDIO)"] --> AR[demo-audio.raw]
    V["demo-video<br/>(-DDUMP_FRAMES, 1920x1080,<br/>DUMP_FPS=60, all 5400 frames)"] --> F["demo-video.fifo<br/>(named pipe)"]
    F --> FF[ffmpeg]
    AR --> FF
    FF --> M[demo.mp4]
```

The raw frames would take 45 GB (1920 × 1080 × 4 bytes × 5400 frames),
so they go through a *named pipe* (`mkfifo`): a special file that is
not stored anywhere, what one program writes into it is read directly
by the other. `DUMP_FPS` places frame `i` at `i × 1000 / 60` ms, rounded
down to the millisecond, since `t` is a whole number of milliseconds.
`VIDEO_W`, `VIDEO_H` and `VIDEO_FPS` can be changed on the command line,
for example `make demo.mp4 VIDEO_W=1280 VIDEO_H=720 VIDEO_FPS=50`.

## Things to try

- Change `DURATION_MS`, or the shifts in the plasma formula (`shr $2`,
  `shr $3`...) to zoom in or out.
- Change the palette phases (`85`, `170`) or speeds for other colors.
- Change the `chords` table (the comments show which note is which) to
  write another song.
- Change the horn curve (`v_hornb`, `v_hornd`, `v_hornc`) to make other
  horns, and check the result with `make demo-frames.raw`.
- Make the orb stretch a little vertically while it falls fast.
- Make the plasma flash on each kick drum: the beat is every
  4 × 5625 samples = 469 ms (the tunnel already flashes on each bar).
- Change the scroller texts `text` and `text2` (upper case only: the
  font has ASCII 32 to 95), or the wave in `scroller`.
- Replace the tunnel texture `u xor v` by another pattern that repeats
  every 256 texels, such as a checkerboard `(u ^ v) & 0x20`.
- Change the order or length of the scenes (`T_ROTO`, `T_GLENZ`...) and
  the `song` table to match.
- Give the glenz object other faces: change `gvtx` and `gface`.
- Change the voxel terrain: the octave amplitudes (`vamp`, starting at
  120), the water level (80) or the colours (`v_terr`).

## Limitations

- Pressing Ctrl-C during the demo skips the display restore. The kernel
  usually restores the console when the device is closed anyway.
- Audio and video share the same start time but are not synchronized
  beyond that; the sound card buffer adds a small delay.
- Only the first connected screen is used, at its preferred resolution
  (up to 8192 pixels wide).
