drm-kmod-firmware: stale ISP 4.1 firmware

Pull request: https://github.com/freebsd/drm-kmod-firmware/pull/45
(open since 2026-12-07), "amdgpu: Update isp_4_1_1.bin to linux-firmware
20260519". It has one commit, 3be8975 on branch
`amdgpu-linux-firmware-20260519` of github.com/ocochard/drm-kmod-firmware,
based on upstream master 2c12915. The commit changes only
`amdgpukmsfw-files/isp_4_1_1.bin`.

## Problem

`isp_4_1_1.bin` is the firmware of the AMD ISP 4.1 camera processor on
Strix Halo. The repository ships the February 2025 build, although
2c12915 ("Update firmwares for DRM drivers", 2026-04-09) synced from
linux-firmware tag 20260519. graphics/gpu-firmware-amd-kmod pins this
tag, so its PORTVERSION suggests firmware that the package does not have.

| Source | Size | md5 | Build string in the blob |
|---|---|---|---|
| drm-kmod-firmware master 2c12915 | 6083536 | 6032620024ffecee4fb92eecc66a85ee | `210721_SMDK 2025/02/14 06:51 E9925 7a54a07e` |
| linux-firmware 20260519 (d962a6a), the pull request | 3859408 | c872d1bafabd9a274487d00c76bda924 | `210721_SMDK 2025/08/22 04:18 E9925 ccb1f23` |

The ISP file has not changed in linux-firmware since a89515d3
(2025-08-25, "amdgpu: Update ISP FW for isp v4.1.1"). Any later tag has
the same file.

## Cause

drm-kmod's `scripts/update-firmwares.sh` copies only the firmware files
that the drm-kmod sources name in `MODULE_FIRMWARE()` or in a `#define`.
drm-kmod 6.12 has no `MODULE_FIRMWARE("amdgpu/isp_4_1_1.bin")`. Linux
added that line in 857ccfc19f9b ("drm/amd/amdgpu: Declare isp firmware
binary file", v6.17). Until drm-kmod has the line, every sync skips the
ISP file. The file came into the repository with a full copy (1da5640,
2025-12-12) and was never refreshed.

## Impact

Measured on an HP ZBook Ultra G1a (Ryzen AI Max+ PRO 395, OmniVision
OV05C camera module) with the test driver `amdisp` (drm-kmod branch
`olivier-amdisp`, described in [amd_isp_camera.md](amd_isp_camera.md)):

- February 2025 build: the ISP boots and accepts the stream set-up, but
  never talks to the sensor. It reads I2C address 0x50 instead of the
  sensor at 0x10, and answers START_STREAM with an error notification,
  so no frame arrives.
- August 2025 build (also what Ubuntu ships in
  linux-firmware-amd-graphics 20260319): `/dev/video0` at 30 fps, NV12
  and YUYV, ten sizes from 640x360 to 2888x1808, tested with v4l2-ctl
  and VLC.

No driver in the drm-kmod tree loads the ISP firmware yet, so the
change affects no current user.

## Not in the pull request

Other files of master also differ from linux-firmware 20260519. The pull
request lists them and offers to refresh them on request.

- 21 existing blobs are older than the tag: dcn_3_6_dmcub.bin,
  gc_11_5_3_imu.bin, gc_11_5_3_me.bin, gc_11_5_3_mec.bin,
  gc_11_5_3_mes1.bin, gc_11_5_3_mes_2.bin, gc_11_5_3_pfp.bin,
  gc_11_5_3_rlc.bin, gc_9_5_0_mec.bin, gc_9_5_0_rlc.bin,
  gc_9_5_0_sjt_mec.bin, psp_13_0_0_ta_kicker.bin, psp_13_0_12_sos.bin,
  psp_13_0_12_ta.bin, psp_13_0_5_asd.bin, psp_14_0_5_ta.bin,
  psp_14_0_5_toc.bin, renoir_mec2.bin, sdma_4_4_4.bin, sdma_6_1_3.bin,
  vcn_5_0_1.bin.
- 6 files of the tag are missing: gc_12_0_1_imu_kicker.bin,
  gc_12_0_1_rlc_kicker.bin, psp_14_0_3_sos_kicker.bin,
  psp_14_0_3_ta_kicker.bin, smu_14_0_3_kicker.bin, vce_1_0_0.bin. Adding
  them also needs entries in `amdgpukmsfw/Makefile`
  (`_VALID_AMDGPUKMODS` and `SUBDIR`), which `gen-makefiles` does not
  write.

## After the merge

1. Upstream tags a release that contains the new file.
2. graphics/gpu-firmware-amd-kmod moves to that tag.
