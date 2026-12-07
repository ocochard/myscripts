#!/bin/sh
# CWR-CE smoke test: install the freshly built package, then drive the engine
# end-to-end on the host's live X session. Meant for ser6 (AMD 680M, xfce on
# slim), which has the game data and the Test-profile benchmark mission.
#
# Usage: CWR-CE_test.sh [path/to/CWR-CE-<ver>.pkg]
#   Without an argument, the newest package in the poudriere builder repo is
#   used. On ser6, scp the .pkg next to this script and pass its path.
#
# Checks:
#   1. all 8 shipped executables are installed
#   2. PoseidonGame / PoseidonServer --version report the package version
#   3. cwr-ce launcher refuses a missing data root (exit 1 + help text);
#      install-cwr-data --help works
#   4. headless PoseidonServer --simulate of Benchmark.Abel for 10 s, clean exit
#   5. PoseidonGame --benchmark on the live display, with sound: BENCHMARK
#      RESULT logged, frames > 0, FPS > 0, OpenAL initialised a device
#   6. PoseidonGame --auto-screenshot: a real PNG of a rendered scene
# 4-6 SKIP when the data root or the benchmark mission is missing; 5-6 SKIP
# when no X session of this user is found.
#
# An already-installed CWR-CE is saved with `pkg create` before the upgrade
# and left replaced by the tested version (README convention); the restore
# command is printed at the end.
set -eu

PORT_NAME=CWR-CE
PKGDIR=/usr/local/poudriere/data/packages/builder-official/.latest/All
DATA_ROOT=${CWR_DATA:-${HOME}/.local/share/CWR/base}
MISSION=${HOME}/.config/CWR/Users/Test/Missions/Benchmark.Abel
WORKDIR=$(mktemp -d /tmp/${PORT_NAME}-test.XXXXXX)
BACKUPDIR=${HOME}/CWR-CE-test-backup
FAILS=0
SKIPS=0

pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*" >&2; FAILS=$((FAILS + 1)); }
skip() { echo "SKIP  $*"; SKIPS=$((SKIPS + 1)); }

cleanup() {
	pkill -f "${WORKDIR}" 2>/dev/null || true
	rm -rf "${WORKDIR}"
}
trap cleanup EXIT INT TERM

# 1. Install. pkg install -fy (not pkg add) so an older install's files go away.
PKG=${1:-$(ls -t ${PKGDIR}/${PORT_NAME}-*.pkg 2>/dev/null | head -1)}
[ -f "${PKG}" ] || { echo "FAIL  no ${PORT_NAME} package found (${PKG:-none})" >&2; exit 1; }
EXPECT_VER=$(pkg query -F "${PKG}" '%v' | sed -e 's/_[0-9]*$//' -e 's/,[0-9]*$//')
PREV=$(pkg query '%v' ${PORT_NAME} 2>/dev/null || true)
if [ -n "${PREV}" ]; then
	mkdir -p "${BACKUPDIR}"
	sudo pkg create -o "${BACKUPDIR}" ${PORT_NAME} >/dev/null
	echo "==> saved installed ${PORT_NAME}-${PREV} to ${BACKUPDIR}/"
fi
sudo env IGNORE_OSVERSION=yes ASSUME_ALWAYS_YES=yes pkg install -fy "${PKG}" >/dev/null
echo "==> installed $(pkg query '%n-%v' ${PORT_NAME}) from ${PKG}"

missing=""
for b in PoseidonGame PoseidonGameDemo PoseidonServer PoseidonStudio \
    PoseidonTetris PoseidonTools cwr-ce install-cwr-data; do
	[ -x /usr/local/bin/${b} ] || missing="${missing} ${b}"
done
[ -z "${missing}" ] && pass "8 executables installed" || fail "missing:${missing}"

# 2. Version, derived from the package (VersionNo.h feeds DISTVERSION).
for b in PoseidonGame PoseidonServer; do
	out=$(env -u DISPLAY /usr/local/bin/${b} --version 2>&1 || true)
	line=$(echo "${out}" | grep -m1 -F "${EXPECT_VER}" || true)
	if [ -n "${line}" ]; then
		pass "${b} --version: ${line}"
	else
		fail "${b} --version printed '$(echo "${out}" | grep -m1 . || true)', expected ${EXPECT_VER}"
	fi
done

# 3. Launcher scripts shipped by the port.
rc=0
out=$(CWR_DATA=${WORKDIR}/nodata /usr/local/bin/cwr-ce 2>&1) || rc=$?
if [ ${rc} -eq 1 ] && echo "${out}" | grep -q 'install-cwr-data --help'; then
	pass "cwr-ce rejects a missing data root"
else
	fail "cwr-ce with missing data root: rc=${rc}"
fi
/usr/local/bin/install-cwr-data --help 2>&1 | grep -qi 'usage' &&
	pass "install-cwr-data --help" || fail "install-cwr-data --help"

if [ ! -d "${DATA_ROOT}" ] || [ ! -f "${MISSION}/mission.sqm" ]; then
	skip "no data root (${DATA_ROOT}) or no ${MISSION}: engine runs skipped"
	echo "==> ${FAILS} failed, ${SKIPS} skipped"
	[ ${FAILS} -eq 0 ]
	exit
fi

export XDG_RUNTIME_DIR=${WORKDIR}/xdg
mkdir -m 700 "${XDG_RUNTIME_DIR}"

# 4. Headless dedicated-server simulation (no display, no GPU).
LOG=${WORKDIR}/server.log
rc=0
timeout -k 10 120 env -u DISPLAY /usr/local/bin/PoseidonServer -C "${DATA_ROOT}" \
    --no-sound --render dummy --simulate "${MISSION}" --duration 10 --stats 5 \
    --log-file "${LOG}" >/dev/null 2>&1 || rc=$?
# The server _exit(2)s when --duration runs out (ServerApplication.cpp).
if [ ${rc} -eq 2 ] && grep -q 'Duration 10s exceeded' "${LOG}"; then
	pass "PoseidonServer --simulate Benchmark.Abel 10 s"
else
	fail "PoseidonServer --simulate: rc=${rc}; last log lines:"
	tail -5 "${LOG}" >&2 2>/dev/null || true
fi

# 5-6 need the user's live X session. Read DISPLAY/XAUTHORITY from a process in
# it; the display number changes when X restarts, so never assume :0.
DISP="" XAUTH=""
for p in $(pgrep -u "$(id -u)" -f 'xfce4-session|xfwm4|startxfce4|xinit' 2>/dev/null); do
	envs=$(procstat -e "${p}" 2>/dev/null | tr ' ' '\n')
	DISP=$(echo "${envs}" | sed -n 's/^DISPLAY=//p' | head -1)
	XAUTH=$(echo "${envs}" | sed -n 's/^XAUTHORITY=//p' | head -1)
	[ -n "${DISP}" ] && break
done
if [ -z "${DISP}" ]; then
	skip "no X session for $(id -un): display runs skipped"
	echo "==> ${FAILS} failed, ${SKIPS} skipped"
	[ ${FAILS} -eq 0 ]
	exit
fi
XAUTH=${XAUTH:-${HOME}/.Xauthority}
echo "==> X session: DISPLAY=${DISP}"

# 5. Benchmark: boots the mission into gameplay, measures, exits by itself.
#    Sound stays on here so OpenAL init and the mixer are exercised too.
LOG=${WORKDIR}/bench.log
rc=0
timeout -k 10 180 env DISPLAY="${DISP}" XAUTHORITY="${XAUTH}" \
    /usr/local/bin/PoseidonGame -C "${DATA_ROOT}" --no-splash \
    --benchmark --test-mission "${MISSION}" --timeout 150 \
    --log-file "${LOG}" >/dev/null 2>&1 || rc=$?
res=$(grep -o 'BENCHMARK RESULT: .*' "${LOG}" 2>/dev/null | tail -1 || true)
frames=$(echo "${res}" | sed -n 's/^BENCHMARK RESULT: \([0-9]*\) frames.*/\1/p')
fps=$(echo "${res}" | sed -n 's/.*= \([0-9.]*\) avg FPS.*/\1/p')
if [ ${rc} -eq 0 ] && [ "${frames:-0}" -gt 0 ] &&
    [ "$(echo "${fps:-0} > 0" | bc)" -eq 1 ]; then
	pass "PoseidonGame --benchmark: ${res#BENCHMARK RESULT: }"
else
	fail "PoseidonGame --benchmark: rc=${rc} result='${res}'; last log lines:"
	tail -5 "${LOG}" >&2 2>/dev/null || true
fi
audio=$(grep -oE '\[AUDIO\] +Init OK: .*' "${LOG}" 2>/dev/null | tail -1 |
    sed -E 's/^\[AUDIO\] +//' || true)
[ -n "${audio}" ] && pass "OpenAL ${audio}" ||
	fail "no '[AUDIO] Init OK' in benchmark log: $(grep -m1 '\[AUDIO\]' "${LOG}" 2>/dev/null || echo none)"

# 6. Framebuffer capture of a rendered frame. A black or empty frame compresses
#    to a few KB; a rendered Malden scene is hundreds of KB.
PNG=${WORKDIR}/frame.png
LOG=${WORKDIR}/shot.log
rc=0
timeout -k 10 120 env DISPLAY="${DISP}" XAUTHORITY="${XAUTH}" \
    /usr/local/bin/PoseidonGame -C "${DATA_ROOT}" --no-splash --no-sound \
    --test-mission "${MISSION}" --auto-screenshot "300:${PNG}" --timeout 90 \
    --log-file "${LOG}" >/dev/null 2>&1 || rc=$?
size=$(stat -f %z "${PNG}" 2>/dev/null || echo 0)
magic=$(od -An -tx1 -N4 "${PNG}" 2>/dev/null | tr -d ' ' || true)
if [ "${magic}" = "89504e47" ] && [ "${size}" -gt 102400 ]; then
	cp "${PNG}" /tmp/${PORT_NAME}-${EXPECT_VER}-frame.png
	pass "auto-screenshot: ${size} bytes PNG (/tmp/${PORT_NAME}-${EXPECT_VER}-frame.png)"
else
	fail "auto-screenshot: rc=${rc} magic=${magic:-none} size=${size}"
	tail -5 "${LOG}" >&2 2>/dev/null || true
fi

[ -n "${PREV}" ] && echo "==> restore previous: sudo pkg install -fy ${BACKUPDIR}/${PORT_NAME}-${PREV}.pkg"
echo "==> ${FAILS} failed, ${SKIPS} skipped"
[ ${FAILS} -eq 0 ]
