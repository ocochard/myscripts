# ZFS on FreeBSD: batch the DMU reads in mappedread()

Patch: [zfs_mappedread_batch.patch](zfs_mappedread_batch.patch), OpenZFS
commit 55fa86bfd on branch `freebsd-mappedread-batch`, against OpenZFS master
b5919a353. In the FreeBSD tree the file is
`sys/contrib/openzfs/module/os/freebsd/zfs/zfs_vnops_os.c`; the same diff
applies to FreeBSD main ef98d1782f6e and de2a735951d4. Test program and
guest script: [zfs_mappedread_batch/](zfs_mappedread_batch/).

## What it brings

On FreeBSD, once any page of a ZFS file is in the page cache (the file
was mapped, or partly sent with `sendfile(2)`), every `read(2)` of that
file reads the uncached part one 4 KiB page at a time, until the cached
pages are reclaimed. The patch reads each run of uncached pages in one
DMU call, as Linux does since fc79b95b5. Such reads go back to the speed
of a file that was never mapped: 1 MiB reads after touching one page go
from about 3600 to 5600 MB/s in a bhyve guest and from 7.4 to 12.3 GB/s
on a Framework Desktop, and llama.cpp MoE expert reads from 8.3 to 12.5
tokens/s. It changes no result (see [Tested](#tested)), and leaves alone
what [What it does not fix](#what-it-does-not-fix) lists.

## Background

**Two caches.** ZFS keeps file data in its own cache, the ARC (Adaptive
Replacement Cache), not in the kernel's page cache. Only `mmap(2)` and
`sendfile(2)` need VM pages: when a process touches a mapped file, or
sends it with `sendfile(2)` (through `VOP_GETPAGES`), `zfs_getpages()`
(module/os/freebsd/zfs/zfs_vnops_os.c) copies the data from the ARC into
pages of the vnode's VM object. The same bytes then live twice in memory.

**Keeping them in sync.** A page mapped writable can hold data newer than
the ARC. So `read(2)` must prefer a resident page over the ARC copy.
`zfs_read()` (module/zfs/zfs_vnops.c) asks
`zn_has_cached_data()`, and if the answer is yes it calls
`mappedread()` instead of reading the ARC directly.

**FreeBSD asks about the whole file.** On FreeBSD that macro ignores the
range it is given (include/os/freebsd/zfs/sys/zfs_znode_impl.h):

```c
#define	zn_has_cached_data(zp, start, end) \
    vn_has_cached_data(ZTOV(zp))
```

`vn_has_cached_data()` is true as soon as one page of the file is
resident. Linux checks the requested range with
`filemap_range_has_page()`.

**mappedread() works one page at a time.** For each 4 KiB page of the
request it looks for a resident, valid page (`page_hold()`); if there is
one it copies it, else it reads that one page from the DMU:

```c
		} else {
			error = dmu_read_uio_dbuf(sa_get_db(zp->z_sa_hdl),
			    uio, bytes, DMU_READ_PREFETCH);
		}
```

So a file with any resident page pays one DMU call (buffer lookup,
locking, copy setup) per 4 KiB for every `read(2)`, instead of one per
chunk. `zfs_read()` cuts a request into chunks of
`zfs_vnops_read_chunk_size`, 32 MiB on 64-bit systems (1 MiB on 32-bit),
so a request of up to 32 MiB is otherwise one DMU call. Pages stay
resident after `munmap(2)`, so a file that was mapped once keeps paying
until the pages are reclaimed.

Where this hurts in practice: llama.cpp mmaps its model files. Any
`read(2)` of a model file while it is mapped (the MoE cache's expert reads,
see `LLM/llama-freebsd-direct-io.md`) goes through this slow path. So does
a `read(2)` of a file that was partly sent with `sendfile(2)`, for example
with HTTP range requests. A file sent whole has every page resident (a
64 MiB file on a 16-CURRENT host: 0, then 16384 of 16384 pages), so its
reads are page copies, which the `allpages` case shows are not the slow
part.

## The problem, measured

`mappedread_test perf` writes a 1 GiB file, loads it into the ARC, and
times sequential 1 MiB `pread()`s: with nothing mapped (`nomap`), after
touching page 0 through `mmap()` (`page0`), after touching one page per
MiB, and after touching every page (`allpages`, all copies from resident
pages). Best of 5 reads. A touch makes more than one page resident: fault
read-ahead, rounded to the 128 KiB record by `zfs_getpages()`, leaves 24
resident pages after `page0` and 16 per MiB after `1 page/MiB` (counted
with `mincore(2)` in the guest).

bhyve guest (4 vCPUs, 8 GiB, pool on an md file, `compression=off`), stock
kernel, 3 boots:

| state | 1 MiB reads, MB/s | 32 MiB reads, MB/s |
|---|---|---|
| nomap | 5520-5607 | 3657-3843 |
| page0 | 3595-3681 | 2825-3001 |
| 1 page/MiB | 3579-3695 | 2856-3001 |

Framework Desktop (Ryzen AI MAX+ 395, FreeBSD main-n292488, ARC capped at
8 GiB), stock zfs.ko, single-state mode (`mappedread_test phase`, one
state per process, 3 alternating runs):

| state | 1 MiB reads, MB/s |
|---|---|
| nomap | 12234-14097 |
| page0 | 7035-7829 |

Touching one page of the file costs 35 % of read throughput in the guest
and 45 % on the hardware.

## The fix

When `page_hold()` finds no page, look at the following pages with
`vm_page_lookup_unlocked()` and extend the DMU read over all of them that
are not in the VM object. The read stops before the next page that is in
the object, which the loop then copies (if valid) or reads (if not).

```c
		} else {
			/*
			 * Extend the read over the following pages that are
			 * not in the object, so they take one dmu call.
			 */
			while (bytes < len && vm_page_lookup_unlocked(obj,
			    OFF_TO_IDX(start + PAGESIZE)) == NULL) {
				bytes += MIN(PAGESIZE, len - bytes);
				start += PAGESIZE;
			}
			error = dmu_read_uio_dbuf(sa_get_db(zp->z_sa_hdl),
```

This is the FreeBSD side of OpenZFS fc79b95b5 ("linux: batch DMU reads of
non-resident pages in mappedread()"), whose message says FreeBSD "has the
same per-page fallback and could be batched the same way in a follow-up".

```mermaid
flowchart TD
    R["zfs_read(): chunk of up to 32 MiB"] --> C{"zn_has_cached_data()<br/>(FreeBSD: any page of the file)"}
    C -- no --> D["one dmu_read_uio_dbuf() for the chunk"]
    C -- yes --> M["mappedread(): next page"]
    M --> H{"page_hold(): resident and valid?"}
    H -- yes --> P["copy that page (4 KiB)"]
    H -- no --> L["patch: extend over the following pages<br/>that vm_page_lookup_unlocked() does not find"]
    L --> E["one dmu_read_uio_dbuf() for the run"]
    P --> M
    E --> M
```

**Why vm_page_lookup_unlocked().** It reads the object's page trie under
SMR (safe memory reclamation) without the object lock. Its comment in
vm/vm_page.c says the page "may be no longer be present ... Only useful for
opportunistic checks such as inmem()". That is what this needs: the
answer only decides how far one DMU read goes. `inmem()` in kern/vfs_bio.c
uses it the same way. The Linux patch uses `find_get_page()` for the same
role.

**Why it is safe.** A page can be faulted in between the lookup and the
DMU read. `zfs_read()` holds the znode rangelock as reader for the whole
call. `zfs_write()`, `zfs_putpages()`, truncation, hole punching and
clone take it as writer, and `zfs_getpages()` takes it as reader and fills
a new page from the DMU. So the DMU contents of the range cannot change
during the read, and a page faulted in meanwhile holds those same
contents. A dirty page cannot leave the object while the reader lock is
held, because laundering goes through `zfs_putpages()`. So if a page is
absent, its newest data is in the DMU, unless a process stores to it
through a mapping during this read: that store is concurrent with the
read, and returning the older data is a valid result.

**A present but invalid page** (allocated, not yet filled) stops the run.
The next iteration's `page_hold()` does not return it, and the read goes on
from the DMU as before the patch.

### Alternatives

- **One lookup per run instead of one per page**, with
  `vm_page_find_least()` under the object lock. Not done: during a
  single-state page0 run on the hardware, `pctrie_lookup_unlocked` took 5
  of 220 kernel samples (DTrace `profile-4999`), and page0 already reaches
  the nomap rate. It would also add the object lock to a lock-free path.
- **Range-aware `zn_has_cached_data()` on FreeBSD.** It would let a chunk
  with no resident page skip `mappedread()` entirely, and it is what
  Direct I/O needs (see `LLM/llama-freebsd-direct-io.md`). It is a separate
  change: it alters the decision for `zfs_write()`/`update_pages()`,
  Direct I/O and the flush paths, not only reads.
- **Map the resident pages and read everything in one call**, as the
  `mappedread_sf()` comment suggests for sendfile. Larger change; resident
  pages are not the slow part here.

### What it does not fix

- The whole-file test above: a file with any resident page still goes
  through `mappedread()` for every chunk.
- Resident pages are still copied one 4 KiB `uiomove` at a time
  (`allpages` is unchanged).
- Direct I/O (`O_DIRECT`) on a file that is mapped anywhere still falls
  back to buffered reads.
- `mappedread()` always passes `DMU_READ_PREFETCH` and ignores the flags
  `zfs_read()` computed, so an `O_DIRECT` fallback or uncached read of a
  file with a resident page loses `DMU_UNCACHEDIO` and fills the ARC.
  This predates the patch (734eba251, "Wire O_DIRECT also to Uncached
  I/O"), and Linux behaves the same.

## Review

An independent review (fresh agent, freebsd-src `review.md`) found no
correctness bug. It checked the loop arithmetic for misaligned starts and
the last partial page, the integer types, the lock argument against every
writer of the range (`zfs_write()`, `zfs_putpages()`, `zfs_trunc()`,
`zfs_free_range()`, clone), and how a dirty page could leave the object
while the reader lock is held. It also confirmed `vm_page_lookup_unlocked()`
is exported and present on stable/14. Its one taken suggestion added
truncation to the comment (commit 55fa86bfd, comment-only change from the
tested 6a6dd40f1).

## Tested

| configuration | result |
|---|---|
| bhyve guest, stock vs patched kernel (MRTEST = GENERIC-NODEBUG + `options ZFS`, main ef98d1782f6e), 3 boots each | 1 MiB page0: 3595-3681 -> 5533-5680 MB/s (nomap 5520-5659); 32 MiB 1 page/MiB: 2856-3001 -> 4136-4268 MB/s; allpages unchanged within noise (10187-11203 vs 10261-10878) |
| same guest, `mappedread_test verify` (64 MiB; layouts dense: every 7th page dirtied, all pages resident; sparse: every 7th page dirtied with `MADV_RANDOM`, only those resident; permib: one page per MiB dirtied with `MADV_RANDOM`; request sizes 4096 to 3 MiB+7, offsets 0/1/4095, mapped and after `munmap()`; `mincore()` confirms each layout and that the dirtied pages stay modified through the mapped pass) | 0 bad bytes in 90 checks on both kernels, 3 boots each, plus 3 boots each with the pool on a malloc md |
| same guest, mutant kernel whose loop ignores resident pages (`while (bytes < len)`) | dense: 0 bad bytes; sparse: 850410; permib: 22832. The sparse and permib layouts catch a batch that reads over a dirty page; dense alone does not |
| Framework Desktop, stock vs patched zfs.ko (same kernel, de2a735951d4), single-state mode, 3 runs each | page0: 7035-7829 -> 12113-12583 MB/s; nomap 12234-14097 vs 12420-13352 |
| same, `perf` mode, 3-4 runs each | page0: 6651-8334 -> 11507-12651 MB/s |
| same, `verify` (dense, sparse and permib layouts, each reached), 3 runs each | 0 bad bytes in 90 checks on both zfs.ko |
| same, llama.cpp b13331 + FreeBSD direct I/O patch, Qwen4 Q8_0 experts (32 GiB, larger than the 8 GiB ARC) read with `pread()` through the MoE cache, fresh copy of the model | 8.27 / 8.28 -> 12.50 / 12.55 tokens/s (runs 2 and 3); through mmap 7.13 -> 7.35; output identical (md5) |
| ZFS Test Suite `mmap` group (`zfs-tests.sh -T mmap`: setup, mmap_mixed, mmap_read_001_pos, mmap_seek_001_pos, mmap_write_001_pos, mmap_ftruncate, mmap_read_truncate, mmap_eof_extend, mmap_cached_rollback, mmap_cached_receive, cleanup), bhyve guest, OpenZFS userland and ZTS built at 17d376863 (the commit the kernel's zfs-kmod reports) | 11/11 PASS on both kernels, 1 min 48 s each |
| rest of the ZFS Test Suite | not run |
| UFS, other architectures, `PAGE_SIZE` other than 4 KiB | not run (the code is ZFS-only; 4 KiB only) |

Notes on the measurements:
- In the 32 MiB column, patched `1 page/MiB` (4136-4268 MB/s) is faster
  than nomap (3619-3843 MB/s). With nothing mapped, each 32 MiB request is
  one 32 MiB DMU call; with the patch, it is DMU calls of at most 1 MiB
  between the resident pages. That difference is the likely cause; not
  measured.
- A rerun of the guest A/B with the current test program (3 boots each)
  gave 1 MiB page0 3449-3643 -> 5444-5600 MB/s, in line with the table.
- `perf` mode reports a higher nomap rate on the hardware (19-27 GB/s) than
  single-state mode (12-14 GB/s) on both kernels. Compare ratios within one
  mode only.
- One patched `perf` run gave page0 27.6 GB/s, above its nomap; not
  explained, not reproduced in 6 later runs.
- Between boots of the same kernel the nomap rate moved by up to 17 %
  (`powerd` adaptive). The A/B numbers above come from runs alternated on
  the same boot (guest) or from 3 runs per boot (hardware).

How to repeat the guest A/B:

```sh
# two worktrees at the same commit, one with the patch
printf 'include GENERIC-NODEBUG\nident MRTEST\noptions ZFS\n' > sys/amd64/conf/MRTEST
cd sys/amd64/conf && config -d /tmp/kobj MRTEST && cd /tmp/kobj && MODULES_OVERRIDE= make -j32
cc -O2 -static -o testdir/mappedread_test zfs_mappedread_batch/mappedread_test.c
cp zfs_mappedread_batch/run.sh testdir/
sudo FreeBSD/kern-test-vm/mkvm.sh -o /zroot/vm/mr-test.img -s 10G \
    -k /tmp/kobj/kernel:kernel.mr -k /tmp/kobj-base/kernel:kernel.base -t testdir
sudo FreeBSD/kern-test-vm/bootvm.sh -i /zroot/vm/mr-test.img -m 8G kernel.base
sudo FreeBSD/kern-test-vm/bootvm.sh -i /zroot/vm/mr-test.img -m 8G kernel.mr
```

How to repeat the ZTS run (`zfs_mappedread_batch/zts_run.sh` is the guest
script, `runvm-zts.sh` boots with a stdio console and a 1800 s limit,
because bootvm.sh stops the guest after 600 s):

```sh
# OpenZFS userland + ZTS at the commit the kernel imported
git -C openzfs worktree add --detach /tmp/ozfs/zts 17d376863
cd /tmp/ozfs/zts && ./autogen.sh && env MAKE=gmake ./configure \
    --with-config=user --prefix=/usr/local --sysconfdir=/usr/local/etc \
    --localstatedir=/var && gmake -j48 && gmake install DESTDIR=/tmp/ozfs-stage
# image: mkvm.sh -t <dir with zts_run.sh as run.sh>, then into its root:
#   tar -C /tmp/ozfs-stage -cf - . | tar -C $MNT -xpf -
#   pkg -r $MNT install -y ksh93 python3 sudo fio bash libunwind
#   chown -R root:wheel $MNT/usr/local   (ldconfig ignores a non-root dir)
sudo sh runvm-zts.sh kernel.base
sudo sh runvm-zts.sh kernel.mr
```
