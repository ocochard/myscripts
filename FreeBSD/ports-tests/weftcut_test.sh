#!/bin/sh
# weftcut smoke / regression test. Run on a desktop host (X display, GPU),
# e.g. ser6, as the desktop user.
#
#   1. Installs weftcut: the newest poudriere package when PKGDIR has one,
#      else from the configured pkg repos.
#   2. Static checks: launcher, desktop file, app.asar, the native .node
#      addons and weftcut-reaper are executable FreeBSD ELFs whose libraries
#      all resolve; no bundled updater config, default_app.asar or ffmpeg.
#   3. Launches the app with a throwaway XDG_CONFIG_HOME (the real
#      ~/.config/WeftCut is untouched; a running instance keeps its own
#      single-instance lock). "backend init OK" and the MCP listener prove
#      the resourcesPath patch and the napi addons; the reaper child proves
#      the FreeBSD kinfo_proc identity code.
#   4. Drives MCP through the app's own CLI bridge (weftcut mcp): create a
#      project, import a generated 3-scene clip, place it, analyze_clip must
#      find 3 shots, export it and ffprobe the result.
#   5. Encoder: when plain ffmpeg can encode h264_vaapi on this host, the
#      export must have selected h264_vaapi (port's VAAPI probe patch).
#   6. describe_clip against an OpenAI-compatible vision endpoint
#      (LLAMA_URL) must return segments (port's enable_thinking=false patch;
#      a thinking model returned empty content without it). SKIPPED when the
#      endpoint is unreachable or has no vision support.
#   7. Stops the app; the reaper must exit with it.
#
# Requires: sudo (pkg install), python3, ffmpeg/ffprobe (pulled in by the
# package), DISPLAY.
set -eu

PORT_NAME=weftcut
JAIL=builder
TREE=official
PKGDIR=${PKGDIR:-/usr/local/poudriere/data/packages/${JAIL}-${TREE}/.latest/All}

LLAMA_URL=${LLAMA_URL:-http://192.168.100.8:8080}
LLAMA_MODEL=${LLAMA_MODEL:-}
# seconds; generous because a busy server queues the vision request
DESCRIBE_TIMEOUT=${DESCRIBE_TIMEOUT:-300}
START_TIMEOUT=${START_TIMEOUT:-60}

DATADIR=/usr/local/share/weftcut/resources
WORKDIR=$(mktemp -d /tmp/${PORT_NAME}-test.XXXXXX)
export XDG_CONFIG_HOME=${WORKDIR}/config
USERDATA=${XDG_CONFIG_HOME}/WeftCut
export WEFTCUT_USERDATA=${USERDATA}
LOG=${WORKDIR}/app.log
PIDFILE=${WORKDIR}/app.pid
PRE_INSTALLED=no

stop_app() {
	[ -f "${PIDFILE}" ] || return 0
	pid=$(cat "${PIDFILE}")
	kill "${pid}" 2>/dev/null || true
	i=0
	while kill -0 "${pid}" 2>/dev/null && [ ${i} -lt 30 ]; do
		i=$((i + 1)); sleep 1
	done
	kill -9 "${pid}" 2>/dev/null || true
	rm -f "${PIDFILE}"
}

cleanup() {
	stop_app
	rm -rf "${WORKDIR}"
	[ "${PRE_INSTALLED}" = yes ] && return
	sudo pkg delete -y "${PORT_NAME}" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

fail() {
	echo "FAIL  $*" >&2
	[ -f "${LOG}" ] && tail -20 "${LOG}" >&2
	exit 1
}

if [ -z "${DISPLAY:-}" ]; then
	echo "FAIL  DISPLAY is not set (WeftCut is an Electron GUI app)" >&2
	exit 1
fi

# ---------------------------------------------------------------------------
# 1. install
# ---------------------------------------------------------------------------
if pkg info "${PORT_NAME}" >/dev/null 2>&1; then
	PRE_INSTALLED=yes
	echo "NOTE  ${PORT_NAME} already installed; will not uninstall on exit"
fi
PKG=$(ls -t "${PKGDIR}/${PORT_NAME}"-*.pkg 2>/dev/null | head -1 || true)
# SKIP_INSTALL=1 tests the installed package as is: a forced reinstall
# replaces app.asar under any WeftCut already running on the desktop.
if [ "${SKIP_INSTALL:-0}" = 1 ] && [ ${PRE_INSTALLED} = yes ]; then
	echo "==> SKIP_INSTALL=1: testing the installed package"
elif [ -n "${PKG}" ]; then
	echo "==> installing ${PKG}"
	sudo pkg install -fy "${PKG}"
else
	echo "==> installing ${PORT_NAME} from the pkg repos"
	sudo pkg install -fy "${PORT_NAME}"
fi
echo "    $(pkg query '%n-%v' "${PORT_NAME}")"

# ---------------------------------------------------------------------------
# 2. static checks
# ---------------------------------------------------------------------------
echo "==> installed files"
test -x /usr/local/bin/weftcut || fail "launcher missing"
desktop-file-validate /usr/local/share/applications/weftcut.desktop ||
	fail "desktop file invalid"
test -f "${DATADIR}/app.asar" || fail "app.asar missing"
for f in app-update.yml default_app.asar ffmpeg; do
	test ! -e "${DATADIR}/${f}" || fail "${f} should not be installed"
done

ELFS=$(find "${DATADIR}" -type f \( -name '*.node' -o -name weftcut-reaper \))
[ -n "${ELFS}" ] || fail "no native addons found"
n=0
for f in ${ELFS}; do
	file "${f}" | grep -q 'ELF.*FreeBSD' || fail "${f} is not a FreeBSD ELF"
	test -x "${f}" || fail "${f} is not executable"
	if ldd "${f}" 2>/dev/null | grep -q 'not found'; then
		ldd "${f}" | grep 'not found' >&2
		fail "${f} has unresolved libraries"
	fi
	n=$((n + 1))
done
echo "    ${n} native ELFs ok, no bundled updater/default_app/ffmpeg"

# ---------------------------------------------------------------------------
# 3. launch with a throwaway userData
# ---------------------------------------------------------------------------
VLM=no
MODELS_JSON=$(curl -sf -m 5 "${LLAMA_URL}/v1/models" 2>/dev/null) || MODELS_JSON=
if [ -n "${MODELS_JSON}" ]; then
	[ -n "${LLAMA_MODEL}" ] || LLAMA_MODEL=$(printf '%s' "${MODELS_JSON}" |
		python3 -c 'import json,sys; print(json.load(sys.stdin)["data"][0]["id"])')
	VISION=$(curl -sf -m 5 "${LLAMA_URL}/props" 2>/dev/null | python3 -c \
		'import json,sys; print(json.load(sys.stdin).get("modalities",{}).get("vision",False))' \
		2>/dev/null || echo unknown)
	# llama.cpp reports modalities; other servers don't, so only a hard
	# False disables the step.
	[ "${VISION}" != False ] && VLM=yes
fi
mkdir -p "${USERDATA}"
if [ ${VLM} = yes ]; then
	# The VLM endpoint lives in the active model profile, not vlm_config.json.
	python3 - "${USERDATA}/model_settings.json" "${LLAMA_URL}" "${LLAMA_MODEL}" <<'EOF'
import json, sys
path, url, model = sys.argv[1:]
json.dump({"version": 1,
           "profiles": [{"id": "vlm-online",
                         "endpoint": {"url": url + "/v1/chat/completions",
                                      "model": model, "timeout_s": 600}}],
           "active": {"speech": None, "vlm": "vlm-online", "voiceover": None}},
          open(path, "w"))
EOF
fi

# Chromium paces the export's GPU readback by the display: with the monitor
# in DPMS off a 9 s export takes minutes. Wake it.
if command -v xset >/dev/null && xset q 2>/dev/null | grep -q 'Monitor is Off'; then
	echo "NOTE  waking the display (DPMS off stalls export)"
	xset dpms force on
	xset s reset
fi

echo "==> launching weftcut (userData ${USERDATA})"
daemon -p "${PIDFILE}" -o "${LOG}" /usr/local/bin/weftcut
i=0
until grep -q '\[mcp\] listening' "${LOG}" 2>/dev/null; do
	i=$((i + 1))
	[ ${i} -gt "${START_TIMEOUT}" ] && fail "MCP did not start in ${START_TIMEOUT}s"
	grep -q 'TypeError\|Cannot assign to read only' "${LOG}" 2>/dev/null &&
		fail "main process crashed"
	sleep 1
done
grep -q 'backend init OK' "${LOG}" || fail "native backend did not initialise"
APP_PID=$(cat "${PIDFILE}")
REAPER_PID=$(pgrep -P "${APP_PID}" -f weftcut-reaper || true)
[ -n "${REAPER_PID}" ] || fail "weftcut-reaper not running under the app"
CLI=${USERDATA}/cli/weftcut
test -x "${CLI}" || fail "app did not install its CLI at ${CLI}"
echo "    backend init OK, $(grep -o 'listening http[^ ]*' "${LOG}"), reaper ${REAPER_PID}"

# ---------------------------------------------------------------------------
# 4-6. MCP round-trips through the CLI bridge
# ---------------------------------------------------------------------------
echo "==> generating a 3-scene test clip"
CLIP=${WORKDIR}/scenes.mp4
ffmpeg -v error -y \
	-f lavfi -i testsrc2=s=640x360:r=24:d=3 \
	-f lavfi -i smptehdbars=s=640x360:r=24:d=3 \
	-f lavfi -i mandelbrot=s=640x360:r=24 \
	-f lavfi -i sine=f=440:d=9 \
	-filter_complex '[2:v]trim=duration=3,setpts=PTS-STARTPTS[m];[0:v][1:v][m]concat=n=3:v=1:a=0,format=yuv420p[v]' \
	-map '[v]' -map 3:a -c:v libx264 -c:a aac -shortest "${CLIP}"

HWENC=no
if ffmpeg -v error -vaapi_device /dev/dri/renderD128 \
	-f lavfi -i color=c=black:s=640x360:d=0.1 -vf format=nv12,hwupload \
	-c:v h264_vaapi -frames:v 1 -f null - 2>/dev/null; then
	HWENC=yes
fi

echo "==> MCP: project, import, analyze, export$([ ${VLM} = yes ] && echo ', describe')"
python3 -I - "${CLI}" "${WORKDIR}" "${CLIP}" "${VLM}" "${DESCRIBE_TIMEOUT}" <<'EOF' || fail "MCP round-trip failed"
import json, subprocess, sys, time

cli, workdir, clip, vlm, describe_timeout = sys.argv[1:]
p = subprocess.Popen([cli, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     text=True)
n = 0

def rpc(method, params=None, notify=False):
    global n
    msg = {"jsonrpc": "2.0", "method": method}
    if params is not None:
        msg["params"] = params
    if not notify:
        n += 1
        msg["id"] = n
    p.stdin.write(json.dumps(msg) + "\n")
    p.stdin.flush()
    while not notify:
        r = json.loads(p.stdout.readline())
        if r.get("id") == n:
            return r

def call(tool, **args):
    r = rpc("tools/call", {"name": tool, "arguments": args})
    res = r.get("result") or {}
    if "error" in r or res.get("isError"):
        raise SystemExit(f"{tool}: {json.dumps(r)[:600]}")
    if "structuredContent" in res:
        return res["structuredContent"]
    return json.loads(res["content"][0]["text"].splitlines()[0])

rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                   "clientInfo": {"name": "weftcut_test", "version": "1"}})
rpc("notifications/initialized", notify=True)

tools = [t["name"] for t in rpc("tools/list")["result"]["tools"]]
for t in ("create_project", "import_media", "add_layers", "analyze_clip",
          "describe_clip", "start_export", "get_export_status"):
    assert t in tools, f"tool {t} missing"
print(f"    {len(tools)} MCP tools")

call("create_project", name="proj", parent_folder=workdir,
     width=640, height=360, fps={"num": 24, "den": 1})
media = call("import_media", paths=[clip])["media"][0]
mid = media["media_id"]
dur = media.get("duration_us") or 9_000_000
dur = (dur // 1_000_000) * 1_000_000  # stay inside the media
call("add_layers", layers=[{"t_start_us": 0, "t_end_us": dur,
     "content": {"kind": "video", "media_id": mid, "src_in_us": 0}}])

deadline = time.time() + 120
while True:
    try:
        shots = call("analyze_clip", media_id=mid)["shots"]
        break
    except SystemExit as e:
        if "DerivativeNotReady" not in str(e) or time.time() > deadline:
            raise
        time.sleep(2)
assert len(shots) == 3, f"expected 3 shots, got {len(shots)}: {shots}"
print("    analyze_clip found 3 shots at "
      + ", ".join(f"{s['src_start_us'] / 1e6:.1f}s" for s in shots))

if vlm == "yes":
    t0 = time.time()
    d = call("describe_clip", media_id=mid, src_start_us=0,
             src_end_us=3_000_000, fps=4, refresh=True)
    segs = d.get("segments") or []
    assert segs and segs[0].get("text"), f"describe_clip returned no segments: {d}"
    print(f"    describe_clip via {d.get('model')}: {len(segs)} segment(s) "
          f"in {time.time() - t0:.0f}s: {segs[0]['text'][:70]!r}")

out = f"{workdir}/export.mp4"
call("start_export", request_id="weftcut-test", output_path=out)
deadline = time.time() + 300
while True:
    job = call("get_export_status", wait_s=10)["job"]
    if job["state"] == "completed":
        break
    assert job["state"] not in ("failed", "cancelled"), f"export {job}"
    assert time.time() < deadline, "export did not finish in 300s"
print(f"    export completed: {out}")
p.stdin.close()
p.terminate()
EOF

OUT=${WORKDIR}/export.mp4
DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "${OUT}")
CODECS=$(ffprobe -v error -show_entries stream=codec_name -of csv=p=0 "${OUT}" | tr '\n' ' ')
case "${CODECS}" in
*h264*aac*) ;;
*) fail "export streams '${CODECS}', expected h264 + aac" ;;
esac
python3 -c "import sys; d=float(sys.argv[1]); sys.exit(0 if 8.5 <= d <= 9.5 else 1)" "${DUR}" ||
	fail "export duration ${DUR}s, expected ~9s"
ENC=$(sed 's/\x1b\[[0-9;]*m//g' "${LOG}" | grep -o 'resolved encoder plan encoder="[^"]*"' |
	tail -1 | sed 's/.*encoder="//; s/"//')
echo "    ffprobe: ${CODECS}${DUR}s, encoder ${ENC}"
if [ ${HWENC} = yes ] && [ "${ENC}" != h264_vaapi ]; then
	fail "host can encode h264_vaapi but the export used ${ENC}"
fi
[ ${HWENC} = no ] && echo "NOTE  no working h264_vaapi on this host; VAAPI check skipped"
[ ${VLM} = no ] && echo "SKIP  describe_clip: no vision endpoint at ${LLAMA_URL}"

# ---------------------------------------------------------------------------
# 7. shutdown
# ---------------------------------------------------------------------------
echo "==> stopping weftcut"
stop_app
i=0
while kill -0 "${REAPER_PID}" 2>/dev/null; do
	i=$((i + 1))
	[ ${i} -gt 10 ] && fail "weftcut-reaper ${REAPER_PID} outlived the app"
	sleep 1
done
echo "    app and reaper exited"

echo "PASS  ${PORT_NAME}"
