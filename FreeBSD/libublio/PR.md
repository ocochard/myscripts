# PR 1: devel/libublio (maintainer: mandree@)

**Title:** devel/libublio: fix two data corruption bugs, avoid needless reads on sequential writes

**Attach:** `port-devel-libublio.diff`

Bugs fixed:

- `ublio_pio()`: when both edge blocks of a request are uncached and a block
  between them is cached, the lower and upper edge fragments share one buffer.
- `ublio_block_pwrite()`: `pres < u_blocksize(ufh)` compares a signed -1 with a
  `size_t`, so a failed read of an edge block goes unnoticed and garbage is
  written around the caller's data.

Improvement: a partial write to an uncached block no longer reads the block at
once. The written range is tracked, and the block is read only if a write leaves
a gap, someone reads the block, or it is flushed incomplete. FUSE sends 64 KiB
writes and exfat-fuse and ntfs-3g use larger ublio blocks, so every block used
to be read before being written.

Behaviour change: a read error on such a block can be reported by a later
operation or fsync instead of by the write itself.

Benchmark: exfat-fuse 1.4.0, 256 KiB ublio blocks, USB SSD (RTL9210B, 400 MB/s
link), 4 GiB file, `dd bs=1m conv=fsync`, reads after a remount, two rounds:

|         | write (MB/s) | read (MB/s) | device reads during write |
|---------|--------------|-------------|---------------------------|
| before  | 128 / 129    | 249 / 252   | 121-126 MB/s              |
| after   | 263 / 264    | 258 / 250   | 1 MB/s                    |

ntfs-3g, 256 MiB written to a file-backed md(4) image: device reads drop from
256 MB to 0 (throughput not measured).

Testing: `ublio_fuzz.c` compares ublio with a flat memory model. The original
fails 379 of 1501 seeds without I/O errors; the patched version fails none, also
with injected I/O errors. poudriere testport passes on 16.0-CURRENT amd64;
exfat, exfat-utils, ntfs and hfsfuse build. Not tested: power loss or unplugging
during a write, hfsfuse at run time.

# PR 2: filesystems/exfat (maintainer: samm@)

**Title:** filesystems/exfat: use 1 MiB ublio blocks to improve throughput

**Attach:** `port-filesystems-exfat.diff`

I/O to the device is issued one block at a time, so the fixed cost per command
limits throughput with 256 KiB blocks. The cache grows from 16 MiB to 64 MiB
per mount. Independent of PR 1, but most of the write gain needs it.

Same benchmark:

| libublio      | block   | write (MB/s) | read (MB/s) |
|---------------|---------|--------------|-------------|
| 20070103_3    | 256 KiB | 128-132      | 249-261     |
| 20070103_3    | 1 MiB   | 156 (1 run)  | 310 (1 run) |
| PR 1          | 256 KiB | 263 / 264    | 258 / 250   |
| PR 1          | 1 MiB   | 295 / 297    | 309 / 307   |

An 85 GB, 7087 file copy with both changes was verified identical to its source.
poudriere testport passes on 16.0-CURRENT amd64.
