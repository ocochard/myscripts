# FreeBSD

To do: Convert my [Desktop install webpage tips](https://olivier.cochard.me/bidouillage/installation-et-configuration-de-freebsd-comme-poste-de-travail) here

## Index of notes and scripts in this directory

Development notes and tutorials: [docs/README.md](docs/README.md) (kernel patches, loader bug reports, debugging walkthroughs)

Hardware / platform notes:
- [Framework Desktop (Strix Halo) setup notes](Framework-desktop.md) — see also the cross-OS llama.cpp results in [../LLM/benches.FrameWork-Desktop.md](../LLM/benches.FrameWork-Desktop.md)
- [ThinkPad X1 Carbon Gen 12: devices without driver](X1.Carbon.Gen.12.md)
- [HP ZBook Ultra G1a (Strix Halo laptop): devices without driver](HP.ZBook.Ultra.G1a.md)
- [Beelink SER6 (Rembrandt mini PC): devices without driver](Beelink.SER6.md)
- [Intel NUC 13 Pro (Raptor Lake mini PC): devices without driver](Intel.NUC13.Pro.md)
- [NETINT Quadra VPU on FreeBSD](docs/netint_quadra.md) — how the card works, libxcoder / FFmpeg / GStreamer port results, firmware upgrade tool; live demo in [netint_demo/](netint_demo/)

Install / system setup:
- [install-server.sh](install-server.sh) — post-install setup for a FreeBSD server
- [install-desktop.sh](install-desktop.sh) — post-install setup for a FreeBSD desktop
- [update-fbsd.sh](update-fbsd.sh) — FreeBSD update helper
- [upgrade-from-memstick.md](upgrade-from-memstick.md) — upgrade an installed root-on-ZFS system from a live memstick into a new boot environment, without a source tree
- [knobs.sh](knobs.sh) — apply tuning knobs / sysctls
- [packages.list](packages.list): ports list built by poudriere in update-fbsd.sh; [deforaos.pkg.list](deforaos.pkg.list): DeforaOS desktop ports
- [rootfs/](rootfs/): reference config files (loader.conf, periodic.conf, fstab examples, bootmail rc.d, daily pkg upgrade)

Test & benchmark orchestration:
- [loop-kyua-test.sh](loop-kyua-test.sh) — repeat a kyua test run
- [testPR.sh](testPR.sh) — apply and test a FreeBSD pull request
- [tmux-bench.sh](tmux-bench.sh) — tmux-based benchmark harness
- [tmux-workstation.sh](tmux-workstation.sh) — tmux workstation layout
- [flamegraph.sh](flamegraph.sh) — generate flamegraphs from DTrace
- [freebsd-memory.sh](freebsd-memory.sh) — memory introspection
- [bhyve-GPU.sh](bhyve-GPU.sh) — bhyve GPU passthrough helper
- [pf-big-table.sh](pf-big-table.sh) — pf large-table benchmark
- [loop_until_failure.sh](loop_until_failure.sh): run a command line in a loop until it fails

Bug reproducers and patch tests:
- [bhyve-efault-repro.c](bhyve-efault-repro.c): bhyve dies with "vm_run error -1, errno 14" when a guest writes to the read-only vmgenid page; bug report: [bhyve-efault.bug.txt](bhyve-efault.bug.txt)
- [repro_tun_destroy_deadlock.sh](repro_tun_destroy_deadlock.sh): reproduce the tun_destroy(9) deadlock; [test_tun_destroy_patch.sh](test_tun_destroy_patch.sh): validate the EBUSY fix ([docs/tun_destroy_deadlock_case_study.md](docs/tun_destroy_deadlock_case_study.md))
- [tcp_hostcache_mss_test.sh](tcp_hostcache_mss_test.sh): regression test, a stale TCP hostcache MTU clamps the advertised MSS

UEFI network boot ([iPXE.md](iPXE.md) explains the whole subject; § numbers below are its sections):

| Script | VM | How iPXE starts | What iPXE chains | Root filesystem | Special needs | Use it for |
|---|---|---|---|---|---|---|
| [qemu-uefi-inloader-poc.sh](qemu-uefi-inloader-poc.sh) | qemu | firmware PXE, SLIRP TFTP | main `loader.efi memdisk=` (§7f) | stock `.img.xz` memstick, fetched by the loader into RAM | `loader.efi` from main (16.0-CURRENT); not in stable/15 | **recommended**; `DISK=path` adds a persistent target disk for a real install |
| [bhyve-uefi-http-poc.sh](bhyve-uefi-http-poc.sh) | bhyve | firmware **UEFI HTTP boot** (`-T`: PXE/TFTP) | main `loader.efi memdisk=` (§7f) | same memstick, staged and served from this host | root, dnsmasq, tap+bridge; patched bhyve edk2 for HTTP (PR 298499) | the same route on bhyve, and firmware HTTP boot with no TFTP |
| [qemu-uefi-memdisk-poc.sh](qemu-uefi-memdisk-poc.sh) | qemu | firmware PXE, SLIRP TFTP | `memdisk_uefi.elf` + image (§7d) | stock release ISO, republished as RAM disk + ACPI NVDIMM | memdisk_uefi built against pre-2026 iPXE, `nvdimm.ko` typed at the loader prompt (`-a`: expect) | a loader without `memdisk=` (15.x release) |
| [qemu-uefi-boot.sh](qemu-uefi-boot.sh) | qemu | `ipxe.efi` on a local ESP, no firmware netboot (§8) | any PE payload, default `netboot.xyz.efi` | whatever the payload boots | `--mdroot`: /usr/src, root, buildkernel | testbed: iPXE without firmware netboot, or `--mdroot` (MD_ROOT kernel, no network in boot path) |

The default loader URL, `people.freebsd.org/~olivier/iPXE/loader.x64.efi`, is a main build (`f22d65998fe1`, 2026-11-08) plus the five loader fixes in [docs/](docs/) (`loader_*.patch`, md5 `16ad80c0365e97fcb0da929f7aa9b59e`), not yet upstream. Stock main still allocates the image as `EfiLoaderData`, which lets the kernel overwrite the root filesystem at runtime, with or without `EFI_RAM_DISK_PROTOCOL` (reproduced in bhyve with the 15.1 disc1 ISO). With the trim patch it boots the stock 15.1 disc1 ISO and kernel (tested in bhyve, 2026-10-19). An image allocated at its exact size (uncompressed, or zstd with a frame size) that lands at the top of RAM still needs the kernel patch `docs/md_preload_mapdev.patch`, otherwise it panics in `mdstart_preload` (`docs/bugreport_loader_memdisk_memtype.md`).

- [ipxe-scripts/embed-chain-autoexec.ipxe](ipxe-scripts/embed-chain-autoexec.ipxe): `EMBED=` script that breaks the iPXE-loads-iPXE loop when DHCP cannot match option 77 (iPXE.md §5b)
- [ipxe-scripts/chain-bios.ipxe](ipxe-scripts/chain-bios.ipxe) — BIOS-era reference script; cannot work under UEFI, kept to show what the above had to replace
- [mkipxe-disk.sh](mkipxe-disk.sh): build the smallest bootable UEFI iPXE disk image (GPT, one ESP)
- [memdisk-poc/](memdisk-poc/): in-tree `loader.efi memdisk=` vs `memdisk_uefi.elf` + `nvdimm.ko` test, and lsdev probe runs

Ports / packaging helpers:
- [generate_GH_TUPLES.sh](generate_GH_TUPLES.sh) — generate `GH_TUPLE` lines for a port
- [poudrire-build-log.sh](poudrire-build-log.sh) — extract / summarize poudriere build logs
- [pkg-real-size.sh](pkg-real-size.sh) — report actual installed size of pkgs
- [check_missing_lib.sh](check_missing_lib.sh) — find binaries linked to missing libs
- [check-outdated-ports.sh](check-outdated-ports.sh): list ports of a maintainer that are behind upstream (Repology API)

Desktop and games:
- [wine-game.sh](wine-game.sh): prepare a Wine prefix for Windows games (Electron/Chromium, Unreal Engine) and launch one
- [iso-mount.sh](iso-mount.sh): mount a .iso (UDF or ISO9660) as a regular user with mdconfig, operator group + devfs rule, Thunar custom actions
- [scanmem.md](scanmem.md): editing a game value with scanmem (Wine game)
- [record-xorg-demo.sh](record-xorg-demo.sh): record Xorg screen and game audio (virtual_oss loopback) into one demo.mkv
- [hdaa2dot](hdaa2dot): graphviz (default) or mermaid (`-m`) view of the hdaa(4) audio topology, example output: [soundsetup.png](soundsetup.png), [soundsetup.md](soundsetup.md)
- [flac2mp3](flac2mp3): convert every .flac in a directory to .mp3

Misc utilities:
- [dmesg-nycbug.sh](dmesg-nycbug.sh) — submit dmesg to dmesgd.nycbug.org
- [passphrase-generator.sh](passphrase-generator.sh) — passphrase generator
- [ssh-dns-fingerprint.sh](ssh-dns-fingerprint.sh) — generate SSHFP DNS records
- [rotate.pl](rotate.pl) — log rotation helper
- [rename.sh](rename.sh) — batch rename helper
- [scpget.sh](scpget.sh) — scp-based fetch helper
- [rspro.sh](rspro.sh) — rspro helper
- [discovering-getsockname.c](discovering-getsockname.c) — small C demo
- [queue](queue): queue commands (long copies) to run one after the other
- [veos-bhyve.sh](veos-bhyve.sh): boot an Arista vEOS-lab qcow2 image under bhyve
- [lua/hello-world.lua](lua/hello-world.lua): flua as a shell script replacement, first test

Subdirectories:
- [TP/](TP/) — practical-work prep scripts (preparation-master/server, tunnels)
- [async-hid/](async-hid/README.md): FreeBSD hidraw(4) backend for the Rust async-hid crate (design note, skeleton, hardware checks)
- [CI/](CI/): graphviz map of the FreeBSD CI (gv, png, svg)
- [docs/](docs/README.md) — development notes and tutorials
- [frr-topotest-vm/](frr-topotest-vm/README.md) — bhyve guest running the FRR topotests, capturing kernel panics
- [jail/](jail/README.md) — jail management scripts (bridge/nullfs/FRR examples, jail_lib, tests), NETINT card in a jail
- [kern-test-vm/](kern-test-vm/README.md) — boot a kernel under test in a throwaway bhyve guest and read the results back
- [ktls_sendfile/](ktls_sendfile/README.md) — KTLS + sendfile corruption reproducer (FreeBSD 15.0)
- [mesa-dri-video-codecs/](mesa-dri-video-codecs/README.md) — graphics/mesa-dri: enable Vulkan Video encode codecs in RADV
- [moonshine/](moonshine/README.md) — Moonshine on FreeBSD feasibility study
- [monit/](monit/): monit check scripts (fans, temperature, SMART, inotify)
- [npu/](npu/): FastFlowLM on the AMD XDNA NPU under linuxlator (setup, rc script, benchmarks, power and GPU metrics); driver port: [docs/amdxdna_npu.md](docs/amdxdna_npu.md)
- [netint_demo/](netint_demo/README.md) — live NETINT Quadra web demo: hardware transcode with resolution, bitrate, rate control, codec and AI filters, card/CPU/RAM/network load (FreeBSD only)
- [nfsbug/](nfsbug/README.md) — NFSv4.1 client fixes found with Amazon EFS, and their regression tests
- [benches/tcp/](benches/tcp/README.md) — TCP stack and CCA benchmarks
- [benches/nfs/](benches/nfs/) — NFS benchmarks
- [benches/udp/](benches/udp/) — UDP benchmarking C tools
- [benches/buildworld.sh](benches/buildworld.sh) — buildworld benchmark
- [benches/http_bench.sh](benches/http_bench.sh) — HTTP benchmark
- [sendfile/](sendfile/README.md), [tcp_dscp/](tcp_dscp/README.md), [testrss/](testrss/README.md) — small C test programs
- [ports-tests/](ports-tests/README.md) — port-related test scripts
- [sudtrace/](sudtrace/README.md) — LD_PRELOAD system call tracer built on syscall dispatch that also sees Go programs ([docs/procctl_syscall_dispatch.md](docs/procctl_syscall_dispatch.md))
- [video/](video/README.md) — vtblank: paint the console framebuffer black
- [zbook/](zbook/): devd hook that names the ZBook dock USB Ethernet `dock0`

## Building

### Custom install media

Start to build world&kernel:
```
cd /usr/src
sudo make buildworld-jobs buildkernel-jobs update-packages-jobs
```
(add update-packages-jobs for pkgbase user)

Then generate the release media:
```
sudo make -C release -DNOPORTS -DNODOC -DNOSRC -DNOPKGBASE -DNOPKG memstick -j $(nproc)
sudo dd if=/usr/obj/usr/src/amd64.amd64/release/memstick.img of=/dev/your-usb-stick bs=1M
```
(the -DNOPKGBASE is for traditional, no package base, installation type)

Or VM image:
```
make WITH_VMIMAGES=yes VMFORMATS=raw VMSIZE=6g vm-image
```

### Build from a builder, clients on NFS

Process:
- Builder is buildworld buildkernel, beinstall, testing
- if okay, all other servers NFS read-only mount the builder's /usr/src and /usr/obj (their /etc/src\*.conf and /etc/make.conf are in sync)

To avoid all "Read-only file system" message, don't forget to set MAKE_OBJDIR_CHECK_WRITABLE=0 in your env

But in case of libc upgrade, the clients can't upgrade.

First: Run all your commands from root (su) because using sudo, there is a higher chance of it not working during the process.

Example on old-way that doesn't support ZFS BE:
```
make installkernel
/usr/obj/../make: Undefined symbol "__libc_start1@FBSD_1.7
```

Then we can install the new kernel with:
```
LD_PRELOAD=/usr/obj/usr/src/amd64.amd64/lib/libc/libc.so.7 make -j 4 installkernel
etcupdate -p
```

And the `make buildworld` will start working too, but as soon as it replaces your /lib/libc.so.7,
there is a risk it will crash your system :-(
So to prepare to ease the rescue by copying locally the new libc:
```
cp /usr/obj/usr/src/amd64.amd64/lib/libc/libc.so.7 /root
LD_PRELOAD=/usr/obj/usr/src/amd64.amd64/lib/libc/libc.so.7 make -j 4 installworld
```

In case of forcing some LD_PRELOAD, we can end up in different states:
- No impact: Finish the upgrade with an `etcupdate -B`.
- Bad state: All commands end with "Bad system call", you’re good to force power cycle, to continue.
- Very bad state (libc upgrade): still problem after the reboot:
  - reboot in single-user mode (with lot of libc error)
  - from /rescue/sh copy the /root/libc.so.7 in /lib/
  - reboot
- Restart the `make installworld`
- `etcupdate -B`

On a ZFS BE, the upgrade command is:
```
sudo LD_PRELOAD=/usr/obj/usr/src/amd64.amd64/lib/libc/libc.so.7 tools/build/beinstall.sh
```

or with a missing libmd.so.7 and missing libutil.so.10 (from 14.3-RELEASE to 15):
```
sudo LD_PRELOAD="/usr/obj/usr/src/amd64.amd64/lib/libmd/libmd.so.7 \
/usr/obj/usr/src/amd64.amd64/lib/libutil/libutil.so.10" \
tools/build/beinstall.sh
```

The builder links the objdir bootstrap tools (`tmp/legacy`, `tmp/usr/bin`) against its own libraries.
So the client needs every library and symbol version those tools reference.
`ldd` shows a missing soname, but not a missing symbol version (e.g. libc `FBSD_1.9`).
List the libraries to preload before running beinstall.sh:
```
sh pre-beinstall-check.sh [objdir]
/usr/obj/usr/src/amd64.amd64/lib/libc/libc.so.7
    needs FBSD_1.9
/usr/obj/usr/src/amd64.amd64/lib/libutil/libutil.so.10
    needs FBSD_1.8
```

Put each printed path in `LD_PRELOAD`, space separated.
No output means no preload is needed.
The check only covers the bootstrap tools under `tmp/`.

#### beinstall.sh fails with `etcupdate (pre-world) failed!`

beinstall.sh hides the etcupdate output. The pre-world step runs
`etcupdate -p -s /usr/src -D <BE mountpoint> -BF`, then `etcupdate resolve`.
The new BE is a clone of the running system, so the same failure
reproduces on `/`. Run a dry run (`-n`) to see the real error:
```
sudo sh /usr/src/usr.sbin/etcupdate/etcupdate.sh -p -n -s /usr/src -D / -BF
Conflicts remain from previous update, aborting.
```

A previous etcupdate run left unresolved conflicts. List them (`C` = conflict):
```
sudo etcupdate status
  C /etc/login.conf
```

The conflicted copy is under /var/db/etcupdate/conflicts/, with diff3 markers
(`yours` = local file, `original` = old default, `new` = new default):
```
sudo diff -u /etc/login.conf /var/db/etcupdate/conflicts/etc/login.conf
+<<<<<<< yours
 	:memorylocked=unlimited:\
+||||||| original
+	:memorylocked=64K:\
+=======
+	:memorylocked=256K:\
+>>>>>>> new
```

Resolve it with `sudo etcupdate resolve`. At the prompt, enter `mf` to keep
your file, `tf` to take the new file, or `e` to edit and merge by hand.
Non-interactive version that keeps the local file:
```
printf 'mf\n' | sudo etcupdate resolve
sudo etcupdate status      # empty output = no conflict left
```

If you take the new login.conf, run `cap_mkdb /etc/login.conf` after.
Then rerun beinstall.sh.

#### beinstall.sh fails with `No previous tree to compare against`

On a fresh release install (no `/var/db/etcupdate/current`), `beinstall.sh` fails in its pre-world etcupdate step with:
"No previous tree to compare against, a sane comparison is not possible."

etcupdate needs the stock `/etc` tree of the *currently installed* version as its old tree.
Seeding it from the new /usr/src would make old and new identical, and no upstream change would be merged.
So extract it from the source of the installed release (here 15.1) in a writable directory,
because the NFS /usr/src is read-only and holds the newer version:
```
git clone --depth 1 -b releng/15.1 https://git.freebsd.org/src.git /var/tmp/src151
sudo etcupdate extract -s /var/tmp/src151
```

Then run `beinstall.sh` from the NFS tree as above.
If installworld then fails with `Undefined symbol "fts_open@FBSD_1.9"` (legacy `mtree` built against the newer libc),
that is the libc problem: use the `LD_PRELOAD` form above.

When upgrading to -CURRENT there are no `FreeBSD:16` pkg repositories (404 on `pkgmir.geo.freebsd.org`),
and `beinstall.sh` aborts with "Unable to update pkg" and destroys the new BE. Skip it with `NO_PKG_UPGRADE=1`.

Working command from a fresh 15.1-RELEASE to 16.0-CURRENT (builder's /usr/src and /usr/obj NFS-mounted read-only):
```
cd /usr/src && sudo env NO_PKG_UPGRADE=1 MAKE_OBJDIR_CHECK_WRITABLE=0 \
LD_PRELOAD=/usr/obj/usr/src/amd64.amd64/lib/libc/libc.so.7 \
tools/build/beinstall.sh -j $(sysctl -n hw.ncpu)
```

### Build from MacOS (ARM M3 pro)

Great [user guide](https://docs.freebsd.org/en/books/handbook/cutting-edge/#building-on-non-freebsd-hosts).

```
brew install llvm
git clone https://git.freebsd.org/src.git freebsd
mkdir ~/freebsd.obj
cd freebsd
tools/build/make.py --help
MAKEOBJDIRPREFIX=~/freebsd.obj tools/build/make.py -j $(sysctl -n hw.ncpu) TARGET=arm64 TARGET_ARCH=aarch64 buildworld buildkernel
```

## Installation

cf [Install with MS Windows](install-with-MS-Windows.md).

## ZFS

With SSD disks or all trim compliant (off by default):

```
zpool set autotrim=on $pool
```

### Expanding raidz

By replacing all existing disk, one by one by bigger disk, we can expand a raidz.

On this example:
- the zraid name is NAS
- created using RAW disk ada0 to ada4.
  Why RAW disk (no partition)?
  Because this pool is not used to boot the machine, so no need for GPT/UEFI boot partition.
  But if you need a partitionning scheme, you will have to create your partition before the replace
  command and using the correct partition name in place of disk name.

In all case, first enable auto expand feature on this zpool:
```
sudo zpool set autoexpand=on NAS
```

And check the current available space:
```
$ zfs list NAS
NAME   USED  AVAIL  REFER  MOUNTPOINT
NAS   25.7T  2.99T  25.7T  /NAS
```

Then we have multiple ways to replace the disk:

#### Safest

If you have a free disk slot and only one zpool (no danger of removing disk from another zpool),
insert one new bigger disk in this free slot (it will be named ada5 on our example).

Advantage: Your zpool will never be in degraded state during this operation.

And replace the first old-smaller disk (ada0 on this example) with a `zpool replace NAS ada0 ada5`.
Wait for the zpool to finish its resilver, this task could take hours/days depending on the disk size.
For information it takes about 12 hours for a SATA 8TB HDD disk).
Once the zpool state is back to "ONLINE" state, physically replace one old-small disk with a new-bigger one (power off before if no hot-swap support).
If all the disks in our machine are dedicated to this zpool, you don’t have to identify
the exact disk to remove (because all non-ada5 disks are to be replaced), so just physically replace another
disk with a new one and check the status of zpool status to detect which one is now missing.
As example, if you discover that it ada3 that is missing, a `zpool replace NAS ada3` will start
to resilver the zpool re-using the new disk that was replaced.
WAIT for the resilvering process, and repeat for all the other remaining disks using the same method.
If you have multiple pools, then you cannot remove them without identifying the disk to remove
(using the blinking LED tips explained later).

#### Controlled

You don’t need a spare disk space here, but don’t made any mistake by replacing the wrong disk.

Identify the disk by triggering activity on it and looking which LED is blinking:
```
sudo dd if=/dev/ada0 of=/dev/null bs=1m
```

Once identified switch this identified disk offline:
```
sudo zpool offline NAS ada0
```

Physically replace this ada0 with a bigger new one, then double-check you have
unplugged the correct disk, here only ada0 should be in OFFLINE mode:
```
sudo zpool status NAS
```
To double check you are unplugging the correct disk, you can try to trigger activity on
ALL other disks to monitor their LED activity while you are replacing it.
Once confirmed you've replaced the correct one, resilver it (because the previous disk was ada0, you just need
to use one disk name):
```
sudo zpool replace NAS ada0
```

Wait for the end of resilvering (about 12 hours with 8TB SATA disk):
```
sudo zpool status NAS
$ sudo zpool status NAS
  pool: NAS
 state: DEGRADED
status: One or more devices is currently being resilvered.  The pool will
        continue to function, possibly in a degraded state.
action: Wait for the resilver to complete.
  scan: resilver in progress since Fri Jan 23 13:43:00 2026
        2.43T / 32.2T scanned at 6.56G/s, 282G / 32.2T issued at 762M/s
        56.4G resilvered, 0.86% done, 12:11:50 to go
config:

        NAME             STATE     READ WRITE CKSUM
        NAS              DEGRADED     0     0     0
          raidz1-0       DEGRADED     0     0     0
            replacing-0  DEGRADED     0     0     0
              ada0/old   OFFLINE      0     0     0
              ada0       ONLINE       0     0     0  (resilvering)
            ada2         ONLINE       0     0     0
            ada1         ONLINE       0     0     0
            ada3         ONLINE       0     0     0
            ada4         ONLINE       0     0     0
```
Then do the same for all others disks (ada1 to ada4 on this example).
Replacing five 8TB disk by five 14TB disks, will take here 12 hours x 5.

You can check that the new disk size are correctly detected by ZFS with a `zpool list -v -p NAS`.
Here is an example output while resilvering the last disk in the zpool:
```
$ zpool list -v -p NAS
NAME                       SIZE           ALLOC           FREE  CKPOINT        EXPANDSZ   FRAG    CAP  DEDUP    HEALTH  ALTROOT
NAS              39857296506880  35378596872192  4478699634688        -  29961691856896      6     88   1.00  DEGRADED  -
  raidz1-0       39857296506880  35378596872192  4478699634688        -  29961691856896      6     88      -  DEGRADED        -
    ada3         14000519643136      -      -        -         -      -      -      -    ONLINE        -
    ada2         14000519643136      -      -        -         -      -      -      -    ONLINE        -
    ada1         14000519643136      -      -        -         -      -      -      -    ONLINE        -
    ada0         14000519643136      -      -        -         -      -      -      -    ONLINE        -
    replacing-4      -      -      -        -         -      -      -      -  DEGRADED        -
      ada4/old   8001563131904      -      -        -         -      -      -      -   OFFLINE        -
      ada4       14000519643136      -      -        -         -      -      -      -    ONLINE        -
```

We notice all new disks are 14TB, and the EXPANDSZ column showing approx 27.2TB that will be added
once the resilvering process finishes and will become at the end:
```
$ zfs list NAS
NAME   USED  AVAIL  REFER  MOUNTPOINT
NAS   25.7T  24.8T  25.7T  /NAS
```


### Boot Environment (BE)

Upgrade from a live memstick into a new BE: [upgrade-from-memstick.md](upgrade-from-memstick.md)

Fixing mess with broken snapshot:
1. Reboot, and in loader screen, choose previous be
2. mount and fix your mess

Example:
- Broken "14.0-CURRENT-20230116.182721" (broken libc)
- So on the FreeBSD loader boot screen, selected previous BE

```
root@broken:~ # bectl list
BE                           Active Mountpoint Space Created
14.0-CURRENT-20220222.111913 -      -          118M  2022-02-23 16:37
14.0-CURRENT-20221031.035546 N      /          70.1M 2022-11-01 20:08
14.0-CURRENT-20230116.182721 R      -          477G  2023-01-16 23:35
default                      -      -          6.42G 2018-03-29 14:44
root@broken:~ # bectl mount 14.0-CURRENT-20230116.182721 /mnt/
Successfully mounted 14.0-CURRENT-20230116.182721 at /mnt/
root@broken:~ # cp /mnt/lib/libc.so.7.bak /mnt/lib/libc.so.7
root@broken:~ # bectl umount 14.0-CURRENT-20230116.182721
root@broken:~ # shutdown -r now "I've fixed my mess!"
```

To cleanup all unused BE (warning: Try no destructive method first):
```
bectl list | grep -v 'NR\|default\|BE' | cut -d ' ' -f 1 | xargs -L1 bectl destroy
```

### Encrypted dataset

Create a dataset named 'work' of your 'zroot' pool, mount it in /work, enable compression and encryption using a passphrase:
```
zfs create -o encryption=on -o compression=zstd keyformat=passphrase -o mountpoint=/work zroot/work
```

After a reboot to mount it:
```
zfs mount -l zroot/work
```
To unmount and unload the key:
```
zfs unmount -u /work
```

## Basic setup

### IPMI or serial

To enable serial output on physical port, IPMI and graphical:
Into /boot/loader.conf (or loader.conf.local):
```
boot_multicons="YES"
console="eficom,efi"
```

Some emulated serial port with IPMI SoL doesn’t use the default 0x3f8, so
search for the correct value with this command:
```
grep 'uart.*port' /var/run/dmesg.boot
uart0: <16550 or compatible> port 0x3f8-0x3ff irq 4 flags 0x10 on acpi0
uart1: <16550 or compatible> port 0x2f8-0x2ff irq 3 on acpi0
```
Here, the first (uart0) is the physical serial port and uart1 is the IPMI SoL.
So to use SoL as default console, add this line:
```
comconsole_port="0x2f8"
```

## NFS

### NFS client

Always mount NFS with:
- (non-NFSv4) soft:Operations fail after timeout instead of hanging forever (default is hard)
- (non-NFSv4) intr: Allow signals to interrupt hung operations
- timeo=10: Wait only 1 second per retry (10 × 0.1s)
- retrans=2: Only retry 2 times before failing
- bg: Retry mount in background if server is down at boot

Without the first 2 options, and with a GENERIC-DEBUG, it will trigger a panic
in case of a mounted NFS directory that is no longer reachable (the deadlock resolver
cannot distinguish NFS timeout from kernel deadlock).

### NFSv4

Tuning NFSv4 server and client (here with a 100G link):

First TCP and NFS tuning on both client and servers:
```
cat >> /boot/loader.conf <<EOF
# Maximum size of a buffer cache block, default: 65536
# x 16
vfs.maxbcachebuf="1048576"
EOF
cat >> /etc/sysctl.conf <<EOF
# TCP x 16 all default values
# Maximum socket buffer size
kern.ipc.maxsockbuf=33554432
# Max size of automatic receive buffer
net.inet.tcp.recvbuf_max=33554432
# Max size of automatic send buffer
net.inet.tcp.sendbuf_max=33554432
# Initial receive socket buffer size
net.inet.tcp.recvspace=1048576
# Initial send socket buffer size
net.inet.tcp.sendspace=524288
EOF
shutdown -r now "Need a reboot to apply vfs.maxbcachebuf"
```

On the server side:
```
mkdir /tmp/nfs
chmod 777 /tmp/nfs/
cat > /etc/exports <<EOF
V4: /tmp
/tmp/nfs -network 1.1.1.0/24
EOF
cat >> /etc/sysctl.conf <<EOF
# Max number of nfsiod kthreads, default: 20
vfs.nfs.iodmax=64
EOF
sysrc nfs_server_enable=YES
sysrc nfsv4_server_enable=YES
sysrc nfsv4_server_only=YES
sysrc nfs_server_maxio=1048576
service nfsd start
```

Testing server local write speed, will be our reference value for the NFS client:
```
root@server:~ # dd if=/dev/zero of=/tmp/nfs/data bs=1M count=20480
20480+0 records in
20480+0 records out
21474836480 bytes transferred in 3.477100 secs (6176076082 bytes/sec)
root@server:~ # units -t '6176076082 bytes' gigabit
49.408609
```

The goal is to reach about 49Gb/s (disk speed) on the NFS client.
About the maximum TCP speed between client and server:
```
root@client:~ # iperf3 -c 1.1.1.30 --parallel 16
[SUM]   0.00-10.00  sec  99.1 GBytes  85.1 Gbits/sec  81693  sender
```

Client setup with tuned NFS mount:
- nconnect=16 : Use 16 TCP sessions to load-share them with the NIC multi-queue and CPU
- readahead=8 : Determines how many blocks will be read ahead when a large file is being read sequentially
- nocto: Disable a safety check by avoiding purging the data cache if they do not match attributes cached by the client
- wcommitsize=67108864 (64MB): Maximum amount of pending write data that the NFS client is willing to cache for each file
```
# mkdir /tmp/nfs
# sysrc nfs_client_enable=YES
# service nfsclient start
# mount -t nfs -o noatime,nfsv4,nconnect=16,wcommitsize=67108864,readahead=8,nocto 1.1.1.30:/nfs /tmp/nfs/
```

Now check the negotiated rsize/wsize (depends on vfs.maxbcachebuf), nconnect, readahead and wcommitsize values:
```
# nfsstat -m
1.1.1.30:/nfs on /tmp/nfs
nfsv4,minorversion=2,tcp,resvport,nconnect=16,hard,nocto,sec=sys,acdirmin=3,acdirmax=60,acregmin=5,acregmax=60,nametimeo=60,negnametimeo=60,rsize=1048576,wsize=1048576,readdirsize=1048576,readahead=8,wcommitsize=67108864,timeout=120,retrans=2147483647
# dd if=/dev/zero of=/tmp/nfs/data bs=1M count=20480
20480+0 records in
20480+0 records out
21474836480 bytes transferred in 7.574187 secs (2835266137 bytes/sec)
# units -t '2835266137 bytes' gigabit
22.682129
# umount /tmp/nfs/
# echo umounting to clear the buffer cache
# mount -t nfs -o noatime,nfsv4,nconnect=16,wcommitsize=67108864,readahead=8,nocto 1.1.1.30:/nfs /tmp/nfs/
root@client:~ # dd of=/dev/zero if=/tmp/nfs/data bs=1M count=20480
20480+0 records in
20480+0 records out
21474836480 bytes transferred in 4.168176 secs (5152094642 bytes/sec)
# units -t '5152094642 bytes' gigabit
41.216757
```

We reach 22Gb/s of writing speed and about 41Gb/s of reading speed.
There is still room for improvement.

## Ports

### Build with DEBUG symbols

```
echo 'WITH_DEBUG_PORTS=devel/clinfo' >> /etc/make.conf
```
Or if using poudriere with jail named 'builder':
```
echo 'WITH_DEBUG_PORTS=devel/clinfo' >> /usr/local/etc/poudriere.d/builder-make.conf
```

### Build cmake with DEBUG symbols

```
~/ipc-bench $ mkdir debug
~/ipc-bench $ cd debug/
~/ipc-bench/debug $ cmake -DCMAKE_BUILD_TYPE=Debug ..
~/ipc-bench/debug $ make
```
### Pkg

From which package did this file come from?
```
pkg which /usr/local/lib/libtinfo.so.6
```

What are the run dependencies of this package:
```
pkg info -dF ../locust/py311-pyzmq-25.0.2_2.pkg
```

Manually extracting the content of a pkg file:
```
mkdir /tmp/pkg
tar -C /tmp/pkg -xvf libcbor-0.12.0.pkg
mkdir /tmp/libcbor
cd /tmp/libcbor
tar -x /tmp/pkg/usr/local/lib/libcbor.a
```

#### `pkg set -n` fails with `UNIQUE constraint failed: packages.name`

Renaming a package prefix in bulk (e.g. the python default-version bump
`sudo pkg set -p -n py311-:py312-` from UPDATING) is implemented as a single
SQLite `UPDATE` on `pkg`'s database. If both `py311-FOO` and `py312-FOO` are
already installed, the UPDATE tries to create a duplicate `packages.name` row
and SQLite aborts the whole transaction — no rename succeeds.

Find the colliding packages:
```
pkg query '%n' | grep -E '^py(311|312)-' | sed -E 's/^py(311|312)-//' | sort | uniq -d
```

For each duplicate, check which side has reverse dependencies (the one to keep)
— format below is `automatic reverse-deps forward-deps`:
```
pkg query '%a %#r %#d' py311-FOO
pkg query '%a %#r %#d' py312-FOO
```

Delete the orphan side (typically the `py312-` one if it has 0 rdeps), then
re-run the `pkg set` command. The same pattern applies to any future
`pkg set -n OLD:NEW` migration.

### Jails

[cf dedicated doc](jail/README.md)

## Extra

### dmesgd.nycbug.org

```
curl -v -d "nickname=$USER" -d "email=$USER@$(hostname)" -d "description=FreeBSD/$(uname -m) on $(kenv smbios.system.maker) $(kenv smbios.system.product)" -d "do=addd" --data-urlencode 'dmesg@/var/run/dmesg.boot' http://dmesgd.nycbug.org/index.cgi
```

### date

Convert time zone, with 06:15 UTC to hours in Los Angeles:
```
TZ=UTC date -z America/Los_Angeles -j 0615
```

### Laptop screen off (black)

From the console or over ssh, set the panel brightness to 0 with backlight(8).
Pick the device in `/dev/backlight/` (here amdgpu):
```
ls /dev/backlight/
backlight -f amdgpu_bl00 0     # black
backlight -f amdgpu_bl00 100   # back on
```
Tested on an AMD OLED laptop, where 0 is fully black.
The panel and GPU display output stay powered: it is not a DPMS off.

# iPXE boot backup

```
mkdir /boot/efi/efi/xyz
cd /boot/efi/efi/xyz
fetch http://boot.netboot.xyz/ipxe/netboot.xyz.efi
efibootmgr --create --loader /boot/efi/efi/xyz/netboot.xyz.efi --label "Netboot.xyz"
```
And write down the boot entry number, but don’t use
`--activate` because it could replace your FreeBSD entry.

Test it as nextboot entry:
```
efibootmgr --bootnext --bootnum bootnum
```

Reboot, then show your boot menu (F12 on Dell) to double check you still have the FreeBSD menu and the new xyz entry.
