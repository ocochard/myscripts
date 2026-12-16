Title: FreeBSD: batch DMU reads of non-resident pages in mappedread()

### Motivation and Context

FreeBSD follow-up to #18741. On FreeBSD `zn_has_cached_data()` checks the
whole file, so once any page is cached (mmap, sendfile), every read goes
through `mappedread()`, which reads each uncached 4 KiB page with its own
DMU call. Example: llama.cpp mmaps its models and `pread()`s experts.

### Description

As in fc79b95b5: extend the DMU read over the following pages that
`vm_page_lookup_unlocked()` does not find. Same safety argument: the
reader rangelock keeps the DMU contents stable.

### How Has This Been Tested?

1 MiB `pread()`s of a 1 GiB file in the ARC, after touching one page via
`mmap()` ([test program](https://github.com/ocochard/myscripts/tree/master/FreeBSD/docs/zfs_mappedread_batch)):

| | stock | patched | nothing mapped |
|---|---|---|---|
| bhyve guest | 3.6 GB/s | 5.6 GB/s | 5.6 GB/s |
| Ryzen AI MAX+ 395 | 7.4 GB/s | 12.3 GB/s | 13 GB/s |

llama.cpp MoE expert reads: 8.3 -> 12.5 tokens/s. Correctness test with
dirty mapped pages (guest and bare metal) and ZTS `-T mmap`: pass.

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
