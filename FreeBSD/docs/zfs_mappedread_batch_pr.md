Title: FreeBSD: batch DMU reads of non-resident pages in mappedread()

### Motivation and Context

Follow-up to #18741, whose commit message notes that "FreeBSD's
mappedread() has the same per-page fallback and could be batched the same
way in a follow-up".

On FreeBSD the problem is wider than on Linux. `zn_has_cached_data()`
ignores its range there (`vn_has_cached_data()`, true once any page of the
vnode's object is resident), so after a file is mapped and touched once,
every `zfs_read()` chunk goes through `mappedread()`. Its fallback then
issues one `dmu_read_uio_dbuf()` per non-resident 4 KiB page. Pages stay
resident after `munmap()`, so the cost lasts until they are reclaimed.

Mapping is not the only way in: `sendfile(2)` also fills the vnode's
pages (through `VOP_GETPAGES`), so a file partly served with `sendfile(2)`
takes the same path on later reads. One way to hit this in practice: llama.cpp
mmaps its model files and also `pread()`s expert tensors from them for its
MoE expert cache.

### Description

When `page_hold()` finds no page, extend the read over the following pages
that `vm_page_lookup_unlocked()` does not find in the object, and read the
run with one `dmu_read_uio_dbuf()` call. This mirrors fc79b95b5, with
`vm_page_lookup_unlocked()` in the role of `find_get_page()`; it is the
lockless lookup `inmem()` in `kern/vfs_bio.c` uses for the same kind of
opportunistic check. Its result is only compared to NULL.

The safety argument is the one from fc79b95b5, checked against the FreeBSD
side: `zfs_read()` holds the rangelock as reader; `zfs_write()`
(`update_pages()`), `zfs_putpages()`, `zfs_trunc()` and `zfs_free_range()`
take it as writer; `zfs_getpages()` fills faulted pages from the DMU under
the reader lock. A dirty page cannot leave the object while the reader lock
is held (laundering goes through `zfs_putpages()`), so a page found absent
cannot hold data newer than the DMU except through a store concurrent with
this read.

A page present but not valid ends the run; the next iteration's
`page_hold()` does not return it and reads it from the DMU, as before.

Not changed: resident pages are still copied one page at a time, and the
whole-object `zn_has_cached_data()` on FreeBSD stays as it is.

### How Has This Been Tested?

Test program (writes a file, loads it into the ARC, times sequential
`pread()`s of the whole file with nothing mapped and after touching page 0
through `mmap()`, which leaves 24 pages resident after fault read-ahead;
best of 5 or 10 reads per run):
https://github.com/ocochard/myscripts/tree/master/FreeBSD/docs/zfs_mappedread_batch

**bhyve guest**, 4 vCPUs, 8 GiB, FreeBSD main ef98d1782f6e with `options ZFS`
(zfs-kmod 2.4.99-1777-g17d376863), pool on an md vnode, `compression=off`,
1 GiB file, default ARC. Stock vs patched kernel, 3 boots each, alternated:

| state | 1 MiB reads, stock | 1 MiB reads, patched | 32 MiB reads, stock | 32 MiB reads, patched |
|---|---|---|---|---|
| nothing mapped | 5520-5607 MB/s | 5542-5659 MB/s | 3657-3843 MB/s | 3619-3700 MB/s |
| page 0 touched (24 pages resident) | 3595-3681 MB/s | 5533-5680 MB/s | 2825-3001 MB/s | 3594-3669 MB/s |
| 1 page per MiB touched (16 pages per MiB resident) | 3579-3695 MB/s | 5466-5620 MB/s | 2856-3001 MB/s | 4136-4268 MB/s |
| all pages resident | 10187-11203 MB/s | 10261-10878 MB/s | 7061-7231 MB/s | 6831-7095 MB/s |

**Bare metal**, Ryzen AI MAX+ 395, 128 GiB, FreeBSD main de2a735951d4,
`vfs.zfs.arc_max=8G`, NVMe pool, stock vs patched `zfs.ko` built from the
same tree (the kernel is unchanged), one state per process, 3 alternated
runs per boot, 1 MiB reads of a 1 GiB file in the ARC:

| state | stock | patched |
|---|---|---|
| nothing mapped | 12234-14097 MB/s | 12420-13352 MB/s |
| page 0 touched | 7035-7829 MB/s | 12113-12583 MB/s |

Same machine, application case: llama.cpp reading 32 GiB of MoE experts
with `pread()` from its own mmap'd model files (larger than the 8 GiB ARC,
so reads come from the pool): 8.3 -> 12.5 tokens/s, identical output. The
same workload reading through the mapping instead: 7.1 -> 7.4 tokens/s.

Correctness: a test that dirties pages of a 64 MiB file through a
`MAP_SHARED` mapping, then compares `pread()` against the expected bytes
for request sizes from 4096 to 3 MiB+7 at offsets 0, 1 and 4095, with the
mapping kept and after `munmap()`. Three layouts: every 7th page dirtied
with all pages resident; every 7th page dirtied under `MADV_RANDOM`, so
only those pages are resident; one page per MiB dirtied under
`MADV_RANDOM`. `mincore()` checks that each layout is reached and that the
dirtied pages stay modified during the reads. In the guest: no mismatch
in 90 checks on both kernels, 3 boots each; on bare metal, the same
with stock and patched `zfs.ko`, 3 runs each. A mutant kernel whose loop
ignores resident pages fails the two sparse layouts (850410 and 22832 bad
bytes) and passes the dense one.

ZFS Test Suite, `-T mmap` (OpenZFS userland and ZTS built at 17d376863,
matching the kernel module), in the guest: 11/11 PASS on both kernels.
The rest of the suite was not run locally.

`scripts/cstyle.pl -cpP` and `scripts/commitcheck.sh`: clean.

### Types of Changes
- [ ] Bug fix (non-breaking change which fixes an issue)
- [ ] New feature (non-breaking change which adds functionality)
- [x] Performance enhancement (non-breaking change which improves efficiency)
- [ ] Code cleanup (non-breaking change which makes code smaller or more readable)
- [ ] Quality assurance (non-breaking change which makes the code more robust against bugs)
- [ ] Breaking change (fix or feature that would cause existing functionality to change)
- [ ] Library ABI change (libzfs, libzfs\_core, libnvpair and libzfsbootenv)
- [ ] Documentation (a change to man pages or other documentation)

### Priority
- [ ] Critical (now: data loss or corruption, a security issue, or the build or CI broken for every PR)
- [ ] High (for the next release: a panic, hang or unimportable pool in normal use, a regression, a test that fails other PRs, or a feature planned for the release)
- [x] Medium (a later release is fine: a fix for an uncommon setup, a new feature, a performance gain, a test or CI improvement)
- [ ] Low (whenever convenient: messages, documentation, cleanups, debug-only issues)

### Checklist
- [x] My code follows the OpenZFS [code style requirements](https://github.com/openzfs/zfs/blob/master/.github/CONTRIBUTING.md#coding-conventions).
- [ ] I have updated the documentation accordingly.
- [x] I have read the [**contributing** document](https://github.com/openzfs/zfs/blob/master/.github/CONTRIBUTING.md).
- [ ] I have added [tests](https://github.com/openzfs/zfs/tree/master/tests) to cover my changes.
- [ ] I have run the ZFS Test Suite with this change applied.
- [x] All commit messages are properly formatted and contain [`Signed-off-by`](https://github.com/openzfs/zfs/blob/master/.github/CONTRIBUTING.md#signed-off-by).
