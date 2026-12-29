# PR 1: devel/libublio (maintainer: mandree@), [PR 302697](https://bugs.freebsd.org/bugzilla/show_bug.cgi?id=302697)

**Title:** devel/libublio: fix three data corruption bugs, avoid needless reads on sequential writes

**Attach:** `port-devel-libublio.diff`

Bugs fixed:

- `ublio_pio()`: when both edge blocks of a request are uncached and a block
  between them is cached, the lower and upper edge fragments share one buffer.
- `ublio_block_pwrite()`: `pres < u_blocksize(ufh)` compares a signed -1 with a
  `size_t`, so a failed read of an edge block goes unnoticed and garbage is
  written around the caller's data.
- If the device size is not a multiple of the block size, the last, short block
  cannot be read or written. exfat-fuse then fails with EIO at the end of the
  volume. With ntfs-3g, `mkntfs` hangs at "Creating backup boot sector" and
  filling the volume fails: likely
  [PR 206978](https://bugs.freebsd.org/bugzilla/show_bug.cgi?id=206978), open
  since 2016. Both work with the patch.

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

The benchmark predates the short last block fix, which does not change the I/O
pattern of this test.

Testing: `ublio_fuzz.c` compares ublio with a flat memory model.

| fuzz seeds failing (of 1501)        | original | patched |
|-------------------------------------|----------|---------|
| device size a multiple of the block | 396      | 0       |
| any device size                     | 1391     | 0       |

The patched version also passes with injected I/O errors. exFAT images of
100, 100.5 and 100.625 MiB filled to the end read back identical with 256 KiB
and 1 MiB blocks. poudriere testport passes on 16.0-CURRENT amd64; exfat,
exfat-utils, ntfs and hfsfuse build (checked before the short last block fix,
which does not change the API). Not tested: power loss or unplugging during a
write, hfsfuse at run time.

# PR 2: filesystems/exfat (maintainer: samm@)

**Title:** filesystems/exfat: use 1 MiB ublio blocks to improve throughput

**Attach:** `port-filesystems-exfat.diff`

I/O to the device is issued one block at a time, so the fixed cost per command
limits throughput with 256 KiB blocks. The cache grows from 16 MiB to 64 MiB
per mount.

**Must be committed after PR 1:** with the current libublio, volumes whose size
is a multiple of 256 KiB but not of 1 MiB would get I/O errors at their end.

Same benchmark:

| libublio      | block   | write (MB/s) | read (MB/s) |
|---------------|---------|--------------|-------------|
| 20070103_3    | 256 KiB | 128-132      | 249-261     |
| 20070103_3    | 1 MiB   | 156 (1 run)  | 310 (1 run) |
| PR 1          | 256 KiB | 263 / 264    | 258 / 250   |
| PR 1          | 1 MiB   | 295 / 297    | 309 / 307   |

An 85 GB, 7087 file copy with both changes was verified identical to its source.
poudriere testport passes on 16.0-CURRENT amd64.
