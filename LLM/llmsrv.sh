#!/bin/sh
# Launch llama-server tuned for Framework Desktop (Strix Halo + RADV).
# Works on all hosts:
#   - framework  (FreeBSD 16-CURRENT, Mesa 26.2, Vulkan; auto-detected)
#   - framework2 (Ubuntu 26.04,       Mesa 26.0, Vulkan)
#   - mac        (macOS, Metal)
#
# Default: qwen4 (Qwen4-35B-A3B Q8_0 + Q8_0 MTP head, llama.cpp b13331).
# Level with Flash-Next in fbsd-quality at twice its prefill and 58 % of its
# memory. If cold starts report 0.00 draft acceptance (Mesa 26 RADV on
# FreeBSD), restart or run SPEC=0.
#
# Usage:
#   ./llmsrv.sh                  # default: qwen4 (MoE Q8_0 + Q8 MTP head)
#   MODEL=flashnext ./llmsrv.sh  # Qwen3.8-Flash-Next UD 3.1 IQ3_XXS + Q8 MTP head
#   SPEC=0 ./llmsrv.sh           # spec-off (no MTP head)
#   VISION=0 ./llmsrv.sh         # text-only (default: on for qwen4)
#   HOST=0.0.0.0 ./llmsrv.sh     # listen on all interfaces (default: 127.0.0.1)
#   CTX=65536 ./llmsrv.sh        # smaller KV reservation (default: 262144)
#   JINJA=0 ./llmsrv.sh          # disable embedded jinja template (default is on)
#   LLAMA_DIR=~/other-llama.cpp ./llmsrv.sh  # override llama.cpp build dir
set -eu

usage() {
  cat <<EOF
Usage: [ENV=val ...] $(basename "$0") [-h|--help]

Environment variables:
  MODEL=qwen4
                DEFAULT. Qwen4-35B-A3B Q8_0 (ggml-org, 49.0 GB) + its Q8_0
                MTP head at N=2: 55.7-55.8 Total TPS at ~4 k on b13331.
                Needs llama.cpp >= b13007 (v1.0.0 fails: "unknown
                pre-tokenizer type: 'qwen4'").
  MODEL=flashnext
                Qwen3.8-Flash-Next 125B/6B-active MoE, Unsloth Dynamic 3.1
                UD-IQ3_XXS (83.6 GB) + self-contained Q8_0 MTP head at N=2:
                45.0-46.1 Total TPS at ~4 k on b13007, acceptance 0.78-0.80.
                Do not substitute a bigger quant: IQ4_XS (93.7 GB) cannot
                load the draft head at the default GTT aperture.
  SPEC=0        Spec-off: no MTP head (default: 1).
  VISION=0|1    Load the vision projector (mmproj) so clients can send
                images. Default: 1 for qwen4, 0 for flashnext (its GTT
                headroom is already spent on the draft head). Falls back
                to text-only with a warning when the mmproj is not cached.
  HOST=addr     Listen address (default: 127.0.0.1)
  PORT=port     Listen port (default: 8080)
  CTX=N         --ctx-size (default: 262144). Native context: 1048576
                (qwen4), 262144 (flashnext). KV memory is reserved up front,
                and cold prefill grows with filled depth: ~3.5 s (qwen4) /
                ~8 s (flashnext) at 4 k, ~31 s / ~73 s at 32 k.
  LLAMA_DIR=dir llama.cpp build dir (default: ~/llama.cpp-b13331)
  JINJA=0       Disable --jinja (default is on — uses the GGUF's embedded
                chat template, routes <think> blocks into reasoning_content,
                and gives agent clients correct tool-call boundaries).
  DRY=1         Enable the DRY sampler. Targets structural repetition without
                punishing legitimate code-syntax repeats the way rep-penalty
                does. Try when the model loops on prose/code blocks.
  DRY_MULT=f    DRY multiplier      (default: 0.8; llama.cpp author-recommended)
  DRY_BASE=f    DRY base            (default: 1.75)
  DRY_ALLOWED=N DRY allowed length  (default: 4; llama.cpp default is 2)
EOF
  exit 0
}

case "${1:-}" in -h|--help|help) usage ;; esac

# USAGE= used to map a task to a slot; refuse it rather than silently start
# the default model in its place.
if [ -n "${USAGE:-}" ]; then
  echo "USAGE was removed; use MODEL=qwen4 or MODEL=flashnext" >&2
  exit 1
fi

MODEL=${MODEL:-qwen4}
HOST=${HOST:-127.0.0.1}
PORT=${PORT:-8080}
CTX=${CTX:-262144}
SPEC=${SPEC:-1}
VISION=${VISION:-}
JINJA=${JINJA:-1}
DRY=${DRY:-0}
DRY_MULT=${DRY_MULT:-0.8}
DRY_BASE=${DRY_BASE:-1.75}
DRY_ALLOWED=${DRY_ALLOWED:-4}

OS=$(uname -s)

# OS-specific setup. Do not set RADV_DEBUG=zerovram: not needed on Mesa 26,
# and it crashed runs on Mesa 25 that succeeded without it.
case "${OS}" in
  FreeBSD)
    kldstat -q -m amdgpu || sudo kldload amdgpu
    device="Vulkan0"
    ;;
  Linux)
    device="Vulkan0"
    ;;
  Darwin)
    device="MTL0"
    ;;
  *)
    echo "unsupported OS='${OS}'" >&2; exit 1 ;;
esac

LLAMA_DIR=${LLAMA_DIR:-${HOME}/llama.cpp-b13331}

HF_HUB="${HOME}/.cache/huggingface/hub"

# Resolve a model file inside a HF cache repo by globbing its snapshots dir.
# HF stores blobs under hashed names; the human-readable filename only exists
# as a symlink in snapshots/<rev>/[subdir/]filename. The snapshot rev differs
# per host (framework vs framework2 fetched at different times), so glob it
# instead of hardcoding. Args: $1=repo dir, $2=relative path under snapshots/<rev>/.
# Echos resolved path or empty.
hf_resolve() {
  for f in "$1"/snapshots/*/$2; do
    [ -e "$f" ] && { echo "$f"; return 0; }
  done
  return 0
}

case "${MODEL}" in
  qwen4)
    # DEFAULT. Qwen4-35B-A3B: the Flash-Next architecture (`qwen4exp`)
    # at 35B/3B active + a 20B n-gram table (IQ4_NL) and a 1-layer MTP head.
    # ggml-org Q8_0, 3 shards, 49.0 GB, plus the 2.0 GB Q8_0 sidecar head.
    # Needs llama.cpp with #33626 (qwen4 vocab and chat parser; v1.0.0
    # refuses the vocab) and the qwen4exp MTP fixes #33702/#33778, which
    # v1.1.1 lacks: b13007 or newer. N=2 is the measured peak on both hosts.
    hf_repo="ggml-org/Qwen4-35B-A3B-GGUF"
    hf_file="Qwen4-35B-A3B-Q8_0-00001-of-00003.gguf"
    hf_draft="mtp-Qwen4-35B-A3B-Q8_0.gguf"
    hf_dir="${HF_HUB}/models--ggml-org--Qwen4-35B-A3B-GGUF"
    hf_mmproj="mmproj-Qwen4-35B-A3B-Q8_0.gguf"
    vision_default=1
    alias="Qwen4-35B-A3B-Q8_0"
    ;;
  flashnext)
    # Qwen3.8-Flash-Next, 125B/6B-active `qwen4exp` MoE, Unsloth Dynamic 3.1
    # UD-IQ3_XXS (83.6 GB, 4 shards; the n-gram table is shard 4) + the
    # self-contained Q8_0 sidecar MTP head. Two load-time traps:
    #
    # 1. The SELF-CONTAINED head re-uploaded 2026-10-05, not the `shared-`
    #    one: mainline cannot borrow the main model's embedding
    #    (`tensor 'token_embd.weight' not found`), and the pre-Oct-05 upload of
    #    the self-contained head aborts with `GGML_ASSERT(buffer) failed`.
    # 2. IQ3_XXS, NOT IQ4_XS (93.7 GB). At the default GTT aperture the draft
    #    head cannot load at ANY --ctx-size (`radv/amdgpu: Not enough memory
    #    for command submission` → ErrorDeviceLost), and the raised aperture
    #    IQ4_XS needs KERNEL-PANICKED frwk-linux (benches.FrameWork-Desktop.md,
    #    "gttsize=120000 panicked the Linux kernel").
    if [ "${CTX}" -gt 262144 ] 2>/dev/null; then
      echo "warning: CTX=${CTX} exceeds the model's native 262144 context;" >&2
      echo "  that needs RoPE/YaRN scaling and is untested here" >&2
    fi
    hf_repo="unsloth/Qwen3.8-Flash-Next-GGUF"
    hf_file="UD-IQ3_XXS/Qwen3.8-Flash-Next-UD-IQ3_XXS-00001-of-00004.gguf"
    hf_draft="MTP/mtp-Qwen3.8-Flash-Next-Q8_0.gguf"
    hf_dir="${HF_HUB}/models--unsloth--Qwen3.8-Flash-Next-GGUF"
    # Off by default: untested next to the draft head, which already sits at
    # the GTT aperture limit (trap 2 above).
    hf_mmproj="mmproj-F16.gguf"
    vision_default=0
    alias="Qwen3.8-Flash-Next-UD-IQ3_XXS-v3.1"
    ;;
  *)
    echo "unknown MODEL='${MODEL}' (use qwen4|flashnext)" >&2; exit 1 ;;
esac

# Both slots: sharded GGUF, pass shard 00001 (llama.cpp opens the rest).
model=$(hf_resolve "${hf_dir}" "${hf_file}")
model_extra=""
if [ "${SPEC}" = "1" ]; then
  draft=$(hf_resolve "${hf_dir}" "${hf_draft}")
  if [ -z "${draft}" ]; then
    echo "${hf_draft} not cached under ${hf_dir}; fetch it or run SPEC=0" >&2
    exit 1
  fi
  alias="${alias}-MTP"
  model_extra="--model-draft ${draft} --spec-type draft-mtp --spec-draft-n-max 2"
fi
# FreeBSD: read the lazy n-gram table into RAM at load. Left mmap'd, prefill
# page-faults it from ZFS and runs at half speed until the pages are
# resident. No gain on Ubuntu.
[ "${OS}" = "FreeBSD" ] && model_extra="${model_extra} --load-mode none --lazy-mode off"

# If the file isn't in the HF cache, hand off to llama-server's -hf/-hff so it
# downloads on first run. Skip --model in that case (-hf is mutually exclusive).
if [ -n "${model}" ]; then
  model_src="--model ${model}"
else
  echo "model file not cached under ${HF_HUB}; downloading via -hf ${hf_repo} -hff ${hf_file}" >&2
  model_src="-hf ${hf_repo} -hff ${hf_file}"
fi

# Vision. --model never loads a projector on its own; -hf auto-loads one for
# these VL-derived weights unless told --no-mmproj.
VISION=${VISION:-${vision_default}}
mmproj_flag="--no-mmproj"
if [ "${VISION}" = "1" ]; then
  mmproj=$(hf_resolve "${hf_dir}" "${hf_mmproj}")
  if [ -n "${mmproj}" ]; then
    mmproj_flag="--mmproj ${mmproj}"
  elif [ -z "${model}" ]; then
    mmproj_flag=""
  else
    echo "warning: ${hf_mmproj} not cached under ${hf_dir}; starting text-only" >&2
  fi
fi

# Sampling preset: Qwen thinking mode, at temp 0.6 (the model cards suggest
# 1.0; 0.6 is what every number in benches.FrameWork-Desktop.md used).
extra='--temperature 0.6 --top-p 0.95 --top-k 20 --min-p 0.0'

# Opt-in loop-mitigation flags. Both default off so bench numbers stay
# comparable to prior runs; enable per-session when a client is looping.
extra_sampler=""
[ "${DRY}" = "1" ] && \
  extra_sampler="--dry-multiplier ${DRY_MULT} --dry-base ${DRY_BASE} --dry-allowed-length ${DRY_ALLOWED}"

# --jinja uses the GGUF's embedded chat template instead of llama.cpp's
# built-in guesser. Required for correct tool-call parsing with agent
# clients (qwen-code, aider).
jinja_flag=""
[ "${JINJA}" = "1" ] && jinja_flag="--jinja"

# Notes on flags intentionally NOT set (see benches.FrameWork-Desktop.md):
# --no-host                      : no-op with a small BIOS UMA carve-out
# --no-mmap / --direct-io        : superseded by --load-mode (set on FreeBSD)
# --ctk q8_0 / --ctv q8_0        : crash Vulkan on FreeBSD; ~no benefit on Ubuntu
# --kv-unified                   : no effect for single-client (parallel slots only)
# --cache-reuse N                : Qwen models use M-RoPE; KV-shifting unsupported
# --batch-size 4096 / --ub 1024  : ~3% slower than 2048/512 (measured on v1.0.0)
# --parallel > 1                 : slots divide ctx; single-client gets full ctx with -p 1

cd "${LLAMA_DIR}"

exec build/bin/llama-server \
  ${model_src} \
  ${mmproj_flag} \
  --alias "${alias}" \
  --device "${device}" \
  --metrics \
  --flash-attn on \
  ${extra} \
  ${extra_sampler} \
  ${jinja_flag} \
  ${model_extra} \
  --batch-size 2048 --ubatch-size 512 \
  --ctx-size "${CTX}" --parallel 1 \
  --log-file /tmp/llama-server.log \
  --host "${HOST}" --port "${PORT}"
