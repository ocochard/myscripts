# FreeBSD direct I/O for the llama.cpp MoE cache

Patch: [llama-freebsd-direct-io.patch](llama-freebsd-direct-io.patch),
against llama.cpp b13331 (9a576d6).

## Background

A Mixture-of-Experts (MoE) model only uses a few experts per token. When
the experts do not fit in GPU memory, llama.cpp can keep them in host
memory (`--cpu-moe`). It then uploads the experts each token needs into a
GPU-side cache (`--moe-cache-mib N`). A cache miss means copying one
expert from the model file to the GPU.

By default the copy reads the expert through the mmap of the GGUF file, so
every miss goes through the page cache. When the model is bigger than RAM
(DeepSeek-V4.1-Flash: 200+ GB of experts), the page cache thrashes. Since
#33698, llama.cpp can instead `pread()` the experts with `O_DIRECT` into a
ring of pinned 2 MiB slots. Direct I/O skips the page cache.

The direct I/O reader is compiled only on Linux, Windows and macOS:

```c
#if defined(__linux__) || defined(_WIN32) || defined(__APPLE__)
```

On FreeBSD, llama.cpp prints `direct I/O is not supported on this
platform, the experts are read through mmap`. In
`llama_moe_cache_mem_available()`, FreeBSD also returns 0, so auto mode
never turns direct I/O on.

## The patch

- `src/llama-mmap.cpp`: on FreeBSD, open the file with `O_RDONLY |
  O_DIRECT`, as on Linux. The alignment is `st_blksize` (the recordsize on
  ZFS: 128 KiB here).
- `src/llama-moe-cache.cpp`: build the direct I/O reader and `read_piece()`
  on FreeBSD, the same POSIX `pread()` path as Linux.
- `llama_moe_cache_mem_available()` on FreeBSD: `v_free_count +
  v_inactive_count` pages, which is close to Linux `MemAvailable`. Neither
  counts the ZFS ARC.

One side effect: `--load-mode dio` now opens model files with `O_DIRECT`
on FreeBSD too, as it does on Linux.

## Test

framework (FreeBSD 16.0-CURRENT main-n292488, ZFS `direct=standard`,
`vfs.zfs.dio_enabled=1`), Qwen4-35B-A3B Q8_0, `--load-mode mmap --cpu-moe
--moe-cache-mib 8192`, 256 tokens at temperature 0. The script is
`/tmp/dio-test.sh` on framework. `LLAMA_MOE_CACHE_DIRECT_IO` forces the
mode.

| build, mode | llama.cpp log | direct I/O read | ZFS `direct_read_count` | tg t/s | output md5 |
|---|---|---|---|---|---|
| stock, forced on | `direct I/O is not supported on this platform` | - | +0 | 21.31 | e80aebf4 |
| patched, forced on | `reading the uploaded experts with direct I/O, 8 threads` | 42 515 MiB | +0 | 22.62 | e80aebf4 |
| patched, auto | `63.60 GiB of memory available, direct I/O off` | - | +0 | 21.97 | e80aebf4 |
| patched, forced off | `direct I/O off` | - | +0 | 22.17 | e80aebf4 |

The patch does what it says in llama.cpp: the files open with `O_DIRECT`,
the reader moves 42.5 GiB, the output is identical, and auto mode now sees
the free memory. **But ZFS never served one direct read.**

Three traps in this test:
- `--load-mode auto` picks `none` with Vulkan on this host. Then the
  experts are not mmap'd, and the direct I/O decision never runs and logs
  nothing.
- `llama-completion` hides library logs unless you pass `-v`.
- A failed first baseline run: a llama-bench right after a build gave
  tg 38.1 instead of 44.5. Let the host settle before measuring.

## Why ZFS falls back

`zfs_setup_direct()` (module/zfs/zfs_vnops.c) keeps a read on the direct
path only if the range holds no cached pages:

```c
if (zn_has_cached_data(zp, zfs_uio_offset(uio),
    zfs_uio_offset(uio) + zfs_uio_resid(uio) - 1)) {
	/* The region is mmap'ed. ... uncached I/O. */
	goto out;
}
```

On Linux this checks the requested range. On FreeBSD the macro ignores the
range (include/os/freebsd/zfs/sys/zfs_znode_impl.h):

```c
#define	zn_has_cached_data(zp, start, end) \
    vn_has_cached_data(ZTOV(zp))
```

`vn_has_cached_data()` is true if the vnode's VM object holds any
resident page. llama.cpp mmaps the whole GGUF and faults in the
attention weights and metadata. So every expert read falls back, even
though the expert ranges themselves were never mapped.

`zfs_read()` then takes `mappedread()`, which copies from resident VM
pages and reads the rest through the ARC. During the run above,
`arc_read_bytes` grew by only 4 MiB for 42.5 GiB read: the experts came
from resident VM pages left by earlier mmap runs.

```mermaid
flowchart TD
    A["pread(O_DIRECT) of an expert"] --> B{"zn_has_cached_data()"}
    B -- "Linux: pages in this range?" --> C{"range mapped?"}
    C -- no --> D["Direct I/O: disk to user buffer"]
    C -- yes --> E["ARC, uncached"]
    B -- "FreeBSD: any page in the file?" --> F["always yes once the GGUF is mmap'd"]
    F --> G["mappedread(): VM pages, else ARC"]
```

### History: a Linux-only change, not a FreeBSD design choice

OpenZFS 3fc92adc4 (Brian Behlendorf, 2023-02-14, "Linux: use
filemap_range_has_page()") added the `start, end` arguments. It switched
Linux to a range check, in preparation for Direct I/O, and kept FreeBSD on
its old whole-object test by ignoring the new arguments. Before that commit
the macro was `zn_has_cached_data(zp)` on both systems. The commit message
gives no FreeBSD reason.

Linux was not really range-aware either until 2024. Since Linux 5.18 the
configure test failed to find `filemap_range_has_page`, and ZFS fell back to
the `z_is_mapped` "was ever mapped" flag, which is the FreeBSD behaviour.
39be46f43 (#16034, 2024-03-30) fixed the detection.

### Second problem: mappedread() reads one page at a time

When `mappedread()` finds no resident page, it calls
`dmu_read_uio_dbuf()` for that one `PAGESIZE` piece. A 2 MiB expert read
turns into 512 DMU calls. OpenZFS #16031 measured this as a 4-10x slowdown
of `read(2)` on a mapped file. #18741 (merged 2026-07-08) batches runs of
non-resident pages, **on Linux only**. Its description says "FreeBSD's
`mappedread()` has the same fallback and could be batched the same way in a
follow-up". FreeBSD main (OpenZFS merge 03a8428afd46, 2026-12-06) has no
such change.

This hits every `read(2)` of an mmap'd file on FreeBSD, not only
`O_DIRECT`. It matches the fresh-copy test: patched direct I/O 7.7 / 8.4 t/s
against 9.0 t/s through the mmap.

Fixed by the FreeBSD port of #18741,
[../FreeBSD/docs/zfs_mappedread_batch.md](../FreeBSD/docs/zfs_mappedread_batch.md):
on framework the same llama.cpp test (forced direct I/O, fresh copy) goes
from 8.27 to 12.5 t/s, against 7.1-7.4 t/s through the mmap.

### Is a range check safe on FreeBSD?

From reading the code (not tested):
- `zfs_getpages()` takes the znode rangelock as `RL_READER` over the
  block-rounded range, so a page fault cannot fill a page while
  `zfs_write()` holds the writer lock.
- `vm_fault` and sendfile insert the page (busy, invalid) **before**
  `zfs_getpages()` takes the rangelock. A range check therefore sees the
  page and falls back. If the page appears just after the check, its fill
  waits for the rangelock and reads the new data.
- `zfs_getpages()` fills whole ZFS blocks (read-behind and read-ahead up to
  `z_blksz`). A check of the pages actually resident stays correct.
- `MAP_PRIVATE` copy-on-write pages live in shadow objects, not in the vnode
  object. They are not file data and do not matter.

Callers of the macro on FreeBSD: `zfs_setup_direct()`, `zfs_read()`
(`mappedread()`), `zfs_write()` (`update_pages()`), and the flush in
`zfs_holey()` and `zfs_clone_range()`. The flush paths flush the whole object
anyway. The deadlock fixed by open PR #19534 (flushing dirty mmap pages
under the teardown lock) is in those same flush paths. Any change there
needs the same care.

## Conclusion and next step

On FreeBSD with ZFS, this patch alone cannot give direct I/O to a file
that is also mmap'd. llama.cpp always mmaps the model in this mode. The
patch is still correct and harmless: reads go through `mappedread()`, as a
buffered read would.

For a real gain, the FreeBSD side of OpenZFS needs a range-aware
`zn_has_cached_data()`. One approach is `vm_page_find_least(obj,
OFF_TO_IDX(start))` and a test that the page found is at or before
`OFF_TO_IDX(end)`. That gives Linux semantics, and it also makes
`mappedread()` skip files that are mapped elsewhere. That is a kernel
patch and needs a reboot to test. Only measure it on a model bigger than
RAM (DeepSeek-V4.1-Flash UD-Q2_K_XL); with Qwen4 everything fits and the
page cache wins.

Not sent upstream: without the kernel change, the FreeBSD gain is not
shown.
