# llama.cpp on Framework Desktop (Strix Halo): FreeBSD vs Ubuntu

Hardware: AMD Ryzen AI MAX+ 395 (Strix Halo) + Radeon 8060S iGPU (gfx1151),
128 GB LPDDR5x UMA (Unified Memory Architecture). Backend: Vulkan (Mesa RADV,
the open-source Vulkan driver for AMD Radeon). Same silicon in both hosts:
`frwk-bsd` (FreeBSD 16-CURRENT) and `frwk-linux` (Ubuntu 26.04).

**Qwen4 speed measurements: llama.cpp b13331 (`9a576d6`), same build on
both hosts, 2026-12-15** ([b13331 vs b13007](#llamacpp-b13331-vs-b13007-qwen4)).
The Qwen4 vs Flash-Next comparison and all Flash-Next numbers are from
b13007 (`8f50b1db9`, 2026-12-05). Served through `LLM/llmsrv.sh` and
measured with `LLM/bench-all.sh`. The cold-prefill analysis is older
(v1.0.0) and says so. Results for models no longer on the hosts are in git
history.

> New to these numbers? **[Concepts](#concepts-what-the-numbers-in-this-document-mean)**
> defines PP / TG / TTFT / Total TPS, what MTP draft *acceptance* is and whether
> a high value is good, and the UMA/GTT/KV memory terms.

## TL;DR

- **Recommended: `MODEL=qwen4`**, Qwen4-35B-A3B (35B/3B-active MoE), 51 GB at
  Q8_0 with its MTP head: 2-2.2× Flash-Next's prefill, 55.7 / 55.8 Total TPS
  (FreeBSD / Ubuntu) at N=2 on b13331, and 11/15 on `fbsd-quality`, level
  with Flash-Next. It needs llama.cpp b13007 or newer: v1.0.0 cannot load it.
  See [Qwen4-35B-A3B vs Qwen3.8-Flash-Next](#qwen4-35b-a3b-vs-qwen38-flash-next).
- **b13331 lifts Qwen4 prefill at depth by 19 %** on both hosts (pp4096 at
  d=32768); no change at d=0. See
  [b13331 vs b13007](#llamacpp-b13331-vs-b13007-qwen4).
- **`MODEL=flashnext`**, Qwen3.8-Flash-Next (125B/6B-active MoE) at Unsloth
  Dynamic 3.1 UD-IQ3_XXS (83.6 GB): 45.0 / 46.1 Total TPS at N=2, draft
  acceptance 0.78-0.80, half Qwen4's prefill. Not cached on the hosts.
- **FreeBSD is ahead when warm**: on both models PP is 5-18 % higher than
  Ubuntu (widest at depth) and TG 2-5 %.
- **FreeBSD must read the n-gram table into RAM.** Both models keep a large
  n-gram embedding table that llama.cpp reads lazily from the mmap'd file;
  on FreeBSD + ZFS that halves cold prefill. `--load-mode none --lazy-mode
  off` fixes it, and `llmsrv.sh` sets it on FreeBSD.
- **FreeBSD MTP server starts can hit a Mesa-26 RADV fault** (CPC write
  fault, sometimes a wedged GPU). 5 of 14 starts on v1.0.0, 0 of 10 on
  b13007. Ubuntu had none.
- **ROCm is dead on gfx1151** (MES, MicroEngine Scheduler, 0x83 firmware
  bug). Vulkan-only.
- **The GTT aperture, not installed RAM, caps model size.** Loading 94 GB
  needed a raised aperture, and on Linux that **panicked the kernel**.

## Which recipe to use

Total TPS on the ~4 k coding prompt, `llmsrv.sh` defaults
(`--ctx-size 131072 --parallel 1`), formatted `frwk-bsd / frwk-linux`.
`llmsrv.sh` runs `~/llama.cpp-b13331` for both recipes.

| Recipe (`MODEL=`)  | Model                                   | Total TPS, MTP N=2 | Draft acceptance | Notes |
|--------------------|-----------------------------------------|-------------------:|-----------------:|-------|
| **`qwen4`** ★      | Qwen4-35B-A3B Q8_0 + MTP head           | **55.7 / 55.8**    | 0.67 / 0.67      | b13331. 49.0 GB + 2.0 GB head. `fbsd-quality` 11/15 (b13007). |
| `flashnext`        | Qwen3.8-Flash-Next UD 3.1 UD-IQ3_XXS + MTP head | 45.0 / 46.1 | 0.78 / 0.80  | b13007; not run on b13331. 83.6 GB + 4.1 GB head. `fbsd-quality` 11 of 14 valid (v1.0.0). Not cached. |

★ = recommended and the `llmsrv.sh` default.

## Recommended runtime config

What `MODEL=qwen4` (the default) runs from `~/llama.cpp-b13331`, with the
files from `ggml-org/Qwen4-35B-A3B-GGUF`:

```sh
llama-server \
  -m Qwen4-35B-A3B-Q8_0-00001-of-00003.gguf \
  --model-draft mtp-Qwen4-35B-A3B-Q8_0.gguf \
  --spec-type draft-mtp --spec-draft-n-max 2 \
  --device Vulkan0 --flash-attn on --no-mmproj --metrics --jinja \
  --temperature 0.6 --top-p 0.95 --top-k 20 --min-p 0.0 \
  --batch-size 2048 --ubatch-size 512 \
  --ctx-size 131072 --parallel 1
```

**Footnotes**:
- **FreeBSD adds `--load-mode none --lazy-mode off`** (`llmsrv.sh` does it).
  See [FreeBSD cold prefill](#freebsd-cold-prefill-the-lazy-n-gram-table).
- **No `--no-host` flag.** It is a no-op with a small BIOS UMA carve-out,
  which both hosts use; see [the `--no-host` non-finding](#the---no-host-non-finding).
- FreeBSD post-boot: `sudo kldload amdgpu` (not autoloaded).
- Pass shard `00001` only; llama.cpp opens the rest of a sharded GGUF.
- Qwen4's native context is 1 048 576 tokens (Flash-Next: 262 144). A large
  `--ctx-size` reserves KV memory up front even when unused, and cold prefill
  grows faster than linearly with filled depth.
- `MODEL=flashnext` runs the same flags with
  `UD-IQ3_XXS/Qwen3.8-Flash-Next-UD-IQ3_XXS-00001-of-00004.gguf` and
  `MTP/mtp-Qwen3.8-Flash-Next-Q8_0.gguf` from `unsloth/Qwen3.8-Flash-Next-GGUF`.

## Hardware, software, and install

Same silicon (Ryzen AI MAX+ 395 + 128 GB LPDDR5x-8000 UMA).

| Component       | `frwk-bsd`                                              | `frwk-linux`                            |
|-----------------|---------------------------------------------------------|-----------------------------------------|
| OS              | FreeBSD 16.0-CURRENT (stock main n291187, `hw.amdiommu.enable=0`) | Ubuntu 26.04.1                |
| Kernel          | FreeBSD kernel + drm-kmod (`drm-latest-kmod` 6.12.x)    | Linux 7.0.0-44-generic                  |
| GPU driver      | [`ocochard/drm-kmod` `strix` branch](https://github.com/ocochard/drm-kmod/tree/strix) | amdgpu in-tree |
| GPU firmware    | `gpu-firmware-amd-kmod-*`                               | linux-firmware (distro)                 |
| Mesa            | 26.2.x ([FreeBSD bug 294948](https://bugs.freebsd.org/bugzilla/show_bug.cgi?id=294948), `mesa-dri` ships the RADV ICD, Installable Client Driver) | 26.0.8 |
| Compiler        | Clang (base system)                                     | GCC 15.2.0                              |
| CPU governor    | `powerd` adaptive                                       | `powersave` (amd-pstate-epp, EPP `balance_performance`) |
| llama.cpp       | b13331 (`9a576d6`) in `~/llama.cpp-b13331`; b13007 in `~/llama.cpp-b13007`, v1.0.0 in `~/llama.cpp` | same |

### Installing on FreeBSD

1. Build+install `strix`-branch drm-kmod from
   [github.com/ocochard/drm-kmod](https://github.com/ocochard/drm-kmod/tree/strix).
   Pull matching `gpu-firmware-amd-kmod-*` ports (dcn-3-1-5, dcn-3-5-1,
   gc-11-5-1, psp-14-0-1, sdma-6-1-1, vcn-4-0-6, vcn-4-0-6-1, vpe-6-1-1).
2. Install Mesa 26 (see [FreeBSD PR 294948](https://bugs.freebsd.org/bugzilla/show_bug.cgi?id=294948)).
   Verify: `pkg info mesa-libs mesa-dri` and `vulkaninfo --summary` reports
   `driverName = radv`.
3. After every reboot: `sudo kldload amdgpu`. Verify with
   `~/llama.cpp-b13331/build/bin/llama-bench --list-devices`.
4. Build llama.cpp with `-DGGML_VULKAN=ON -DLLAMA_BUILD_TESTS=OFF`. On
   b13331 `test-unicode` fails to link on FreeBSD (`undefined symbol:
   pthread_create`). Runtime ICD `libvulkan_radeon.so`
   ships in `mesa-dri` (the `mesa-libgallium` package is OpenGL-only and not
   used by llama.cpp's Vulkan backend).

Since b13331 (#33639) ggml-vulkan builds its own Shaderc. The configure step
downloads the Shaderc, glslang and SPIRV-Tools sources (SHA256-pinned in
`ggml/src/ggml-vulkan/cmake/shaderc/sources.json`), so it needs network
access. On frwk-linux, `. ~/vulkan/1.*/setup-env.sh` (LunarG Vulkan SDK)
before `cmake` is enough for b13331. Without it, configure fails with
`Could NOT find Vulkan`. b13007 also needed
`-DCMAKE_PREFIX_PATH=<sdk>/x86_64` to find `SPIRV-Headers`.

## Concepts: what the numbers in this document mean

Skip if you already know. Every term below appears unexplained in the tables.

### The two phases of a request

A request has two distinct phases with completely different performance
characteristics, which is why they are reported separately:

- **PP: Prompt Processing**, a.k.a. *prefill*. The model reads your whole
  prompt and builds the KV cache. All tokens are processed **in parallel**, so
  this is compute/bandwidth-rich and hits hundreds of tokens/s. Cost scales with
  prompt length, and worse than linearly: attention is O(n²), which is why
  `pp4096` at `d=32768` is far below `pp4096` at `d=0`.
- **TG: Token Generation**, a.k.a. *decode*. The model emits the answer **one
  token at a time**, and each token must re-read the active weights from
  memory. It is therefore **memory-bandwidth-bound**, not compute-bound. A MoE
  reads only its active experts per token, which is why a 3B-active model
  decodes faster than a 6B-active one.

Derived figures:

- **TTFT (Time To First Token)**: wall-clock until the first token appears.
  Dominated by prefill on a cold cache.
- **`d=N` / depth**: how many tokens are *already* in the KV cache before the
  measurement. `d=0` is a cold cache; `d=32768` simulates a long conversation.
- **Total TPS**: `bench_model.py`'s generated tokens (reasoning + content)
  divided by the time from the first to the last token. It is decode speed as
  a client sees it, MTP included, and excludes prefill: read TTFT for that.

### MTP / speculative decoding, and what "acceptance" measures

TG is slow because each token needs a full pass over the model. Speculative
decoding attacks that: a small, cheap **draft model** (here an **MTP**,
Multi-Token Prediction, head: 2.0 GB beside Qwen4's 49 GB) guesses the
next few tokens, and the big model then **verifies them all in a single pass**.
`--spec-draft-n-max N` sets how many tokens it may guess ahead.

The trick is that verification is *exact*: the main model checks each guess
against what it would have produced itself, and discards from the first
mismatch onward. **The output is the same as running without MTP**; only the
speed changes. There is no quality tradeoff to weigh.

**Draft acceptance = accepted draft tokens / total draft tokens.** It is the
guesser's hit rate.

- **Higher is better.** Each accepted token was produced for the price of a
  cheap draft step instead of a full model pass.
- **Low acceptance is worse than useless**, because rejected guesses still cost
  verify compute: a weak head can make throughput *slower* than
  speculation-off (Qwen4 at N=5). **0.00000 means a dead draft head**; the
  throughput number that accompanies it is void, not merely poor. That is the
  single value to watch on a cold start.
- **But acceptance is not the goal, speed is.** Acceptance is a diagnostic
  for *why* a recipe is fast or slow, not a score to maximise.
- Acceptance is **prompt-dependent**, so quote it against a stated prompt.

The two current recipes at N=2 (FreeBSD, ~4 k prompt):

| recipe      | accept | MTP vs spec-off       |
|-------------|-------:|----------------------:|
| `flashnext` | 0.78   | 1.45× (45.0 vs 31.1)  |
| `qwen4`     | 0.63   | 1.21× (51.6 vs 42.5)  |

Flash-Next gains more from MTP, and Qwen4 is still faster overall.

### Memory terms

- **UMA (Unified Memory Architecture)**: CPU and GPU share one pool of RAM;
  there is no separate video memory to copy into.
- **GTT (Graphics Translation Table)**: the aperture through which the GPU
  addresses system RAM. With a 512 M VRAM carve-out, **model weights live in
  GTT**, so the GTT size is the real ceiling on model size, *not* installed RAM.
  See [The GTT aperture](#the-gtt-aperture-caps-model-size): a 66 GB GTT on a
  128 GB machine is what blocked a 93.7 GB model.
- **KV cache**: per-token attention state kept for the whole context.
  `--ctx-size` reserves it up front, so a large context costs memory even when
  unused.

## Methodology

`LLM/bench-all.sh ONLY=flashnext-v31,qwen4-q8 MTP_NS="2 3 4 5"
LOAD_FLAGS="--load-mode none --lazy-mode off"`, both models in one session per
host, with `LLAMA_DIR` pointing at the b13007 build:

- **`llama-bench`**: raw kernel throughput, `pp4096 + tg128` at d=0, 8192,
  32768, fa=1, b=2048, ub=512, r=2, no `--no-host`.
- **`llama-server` + `bench_model.py -t 256 -r 2`**: real client-server
  load at `LLM/coding_prompt.txt` (4 016 tokens served to Qwen4, 4 046 to
  Flash-Next) and `LLM/coding_prompt_32k.txt` (32 931 / 32 961), reporting
  Total TPS.
- **MTP sweep**: `--spec-draft-n-max N ∈ {2, 3, 4, 5}` at the ~4 k prompt.
  Draft acceptance is scraped from `--metrics`
  (`llamacpp:spec_decode_num_{draft,accepted}_tokens_total`), not the log.
  `bench_model.py` samples at temp 0, so acceptance is reproducible: repeated
  configs give identical ratios.
- **`LOAD_FLAGS`** puts both models in RAM at load on both OSes, so the
  FreeBSD cold-prefill penalty stays out of the comparison.

## llama.cpp b13331 vs b13007 (Qwen4)

Qwen4-35B-A3B Q8_0, 2026-12-15, both builds in one session per host, idle
host. `bench-all.sh ONLY=qwen4-q8` without `LOAD_FLAGS`, so llama-bench
runs `--load-mode mmap` and the server uses the llama.cpp default. b13331
was built from a `--depth 1` clone of tag `b13331`. It reports `version:
1.1.1-dev (build 1, commit 9a576d6)`, so `bench-all.sh` labels its rows
`b1.1.1-dev`.

**llama-bench, pp4096 / tg128, b13007 → b13331:**

| host | depth | pp4096 | tg128 |
|---|------:|---|---|
| frwk-bsd   | 0     | 1220 → 1209 | 44.47 → 45.18 |
| frwk-bsd   | 8192  | 1112 → 1107 | 42.71 → 43.63 |
| frwk-bsd   | 32768 | **833 → 994 (+19 %)** | 40.16 → 41.63 (+4 %) |
| frwk-linux | 0     | 1244 → 1220 | 43.84 → 43.93 |
| frwk-linux | 8192  | 1065 → 1070 | 41.67 → 42.52 |
| frwk-linux | 32768 | **813 → 964 (+19 %)** | 39.31 → 41.08 (+5 %) |

The gain at depth comes from QSA attention reading K/V row lists instead of
a mask over the whole cache (#33007), with the Vulkan op for it (#34421).
b13304 does not have #34421; b13331 is the first named release with it. At
d=0 nothing moves: the RADV fix #33651 (MMQ magic bias off on RDNA3) did
not show its announced 3-9 % PP here.

**b13331, `llama-server` + `bench_model.py`, frwk-bsd / frwk-linux:**

| prompt | TTFT | Total TPS spec-off | Total TPS MTP N=2 (acceptance) |
|---|---|---|---|
| ~4 k  | 3.57 / 3.51 s | 43.4 / 43.1 | **55.7 / 55.8** (0.67 / 0.67) |
| ~32 k | 29.9 / 30.6 s | 40.8 / 40.6 | - |

MTP sweep at ~4 k, frwk-bsd / frwk-linux: N=2 55.7 / 55.8, N=3 55.0 /
54.8, N=4 53.7 / 52.2, N=5 43.7 / 42.4. N=2 stays the peak. The b13007 MTP
figures (51.6 / 50.1, acceptance 0.63 / 0.62) come from the 2026-12-05
session with `LOAD_FLAGS` set, not from this one, so the +8-11 % is not a
same-session A/B.

**Trap:** the first b13007 llama-bench on frwk-bsd ran right after the
b13331 build and gave tg128 38.07 at d=0. Re-run on an idle host: 44.47,
the 2026-12-05 figure. Let the host settle after a build before measuring.

## Qwen4-35B-A3B vs Qwen3.8-Flash-Next

`Qwen/Qwen4-35B-A3B` (released 2026-12-04) is the Flash-Next architecture
scaled down: arch `qwen4exp`, 35B total / 3B active, 256 experts (8 routed +
1 shared), 40 layers of the same Gated DeltaNet / Qwen Sparse Attention
layout, a 10 M-entry n-gram table (20B params) and a 1-layer MTP head. Native
context 1 048 576. Files: `ggml-org/Qwen4-35B-A3B-GGUF` revision `d41263c4`,
Q8_0 in 3 shards (49.0 GB, n-gram table at IQ4_NL) plus
`mtp-Qwen4-35B-A3B-Q8_0.gguf` (2.0 GB).

Qwen3.8-Flash-Next is the same architecture at 125B / 6B active (512 experts,
10 routed + 1 shared, 48 layers, 20 M-entry n-gram table), measured here as
Unsloth Dynamic 3.1 UD-IQ3_XXS (83.6 GB) with its self-contained Q8_0 MTP head
(4.1 GB).

**Build.** Qwen4 needs llama.cpp with #33626 (`model: qwen4`, tokenizer and
chat parser, merged 2026-12-03); v1.0.0 refuses it with `error loading model
vocabulary: unknown pre-tokenizer type: 'qwen4'`. The first named release
with #33626 is v1.1.1, but the `qwen4exp` MTP fixes #33702 and #33778 came
after it, on 2026-12-05. b13007 has all three, and it is also faster than
v1.0.0 for Flash-Next: MTP N=2 42.9 → 45.0 (FreeBSD) and 40.6 → 46.1
(Ubuntu), FreeBSD pp4096 at d=32768 343 → 422.

**llama-bench, pp4096 / tg128, FreeBSD / Ubuntu:**

| depth | Flash-Next PP | Qwen4 PP | Flash-Next TG | Qwen4 TG |
|------:|--------------:|---------:|--------------:|---------:|
| 0     | 568.6 / 530.6 | **1240.0 / 1177.9** | 32.87 / 31.41 | **44.41 / 43.19** |
| 8192  | 514.3 / 465.2 | **1117.8 / 1003.6** | 31.49 / 30.04 | **42.78 / 42.12** |
| 32768 | 422.5 / 364.8 | **835.2 / 705.1**   | 30.03 / 28.79 | **40.08 / 38.82** |

**`llama-server` + `bench_model.py`, spec-off, FreeBSD / Ubuntu:**

| prompt | Flash-Next TTFT, Total TPS | Qwen4 TTFT, Total TPS |
|---|---|---|
| ~4 k  | 8.2 / 8.8 s, 31.1 / 29.7 | **3.5 / 3.7 s, 42.5 / 41.6** |
| ~32 k | 72.7 / 80.1 s, 29.2 / 27.9 | **31.3 / 35.3 s, 39.4 / 37.7** |

**MTP sweep at ~4 k, Total TPS (draft acceptance):**

| N | Flash-Next FreeBSD | Flash-Next Ubuntu | Qwen4 FreeBSD | Qwen4 Ubuntu |
|--:|---|---|---|---|
| 2 | 45.0 (0.78) | 46.1 (0.80) | **51.6** (0.63) | **50.1** (0.62) |
| 3 | 43.4 (0.65) | 42.8 (0.68) | 50.6 (0.51) | 47.7 (0.52) |
| 4 | 44.4 (0.60) | 44.1 (0.65) | 44.8 (0.36) | 40.0 (0.39) |
| 5 | 44.7 (0.59) | 38.3 (0.52) | 39.1 (0.29) | 36.1 (0.31) |

Qwen4's head lands fewer drafts, so MTP adds only +21 % (Flash-Next: +45-55
%), and at N=5 Qwen4 is slower than spec-off. N=2 is the peak for both
models on both hosts, or within the noise of N=3.

**Agentic quality**, `fbsd-quality` t1-t5 × 3 reps: Qwen4 11/15 (`v49`,
b13007, agent user `fbsdq`), median `model_s` 821, 3 h 46 min for the sweep.
Flash-Next UD 3.1 passed 11 of 14 valid attempts (`v46`, v1.0.0), median
`model_s` 1 302, ~6 h 20 min. Level within noise; details in
[fbsd-quality/README.md](fbsd-quality/README.md).

**Verdict:** Qwen4 matches Flash-Next's agentic score at 2-2.2× the prefill,
9-15 % more MTP decode and 58 % of the memory, so it is the `llmsrv.sh`
default.

### Flash-Next notes

For anyone serving `MODEL=flashnext`:

- **Use the Unsloth Dynamic 3.1 upload** (2026-11-04, 4 shards; the n-gram
  table is its own shard `-00004-of-00004`). Against the earlier 3-shard
  upload it raised draft acceptance at every N (0.81 vs 0.72-0.73 at N=2 on
  v1.0.0), spec-off speed was unchanged, and `fbsd-quality` gave 11 of 14
  valid attempts vs 10/15.
- **Use the self-contained MTP head** (re-uploaded 2026-10-05, 4 137 429 120 B,
  md5 `06f833bea518d9e7e4050d47806a42fa`). The `shared-` heads fail
  (`tensor 'token_embd.weight' not found`), and the pre-2026-10-05 upload
  aborts with `GGML_ASSERT(buffer) failed`.
- **Stay on IQ3_XXS.** UD-IQ4_XS (93.7 GB) needs a raised GTT aperture; on
  Linux that aperture panicked the kernel, and at the default aperture the
  draft head cannot load at any `--ctx-size`. See
  [The GTT aperture](#the-gtt-aperture-caps-model-size).

## FreeBSD cold prefill: the lazy n-gram table

Measured on Flash-Next with llama.cpp v1.0.0 (2026-11-26); Qwen4's 20B
n-gram table is loaded the same way, and `llmsrv.sh` gives both slots the fix.

llama.cpp keeps Flash-Next's `per_layer_token_embd.weight` (IQ4_NL, the
n-gram table, 27 466 MiB) on the CPU as a **lazy-read** tensor
(`LLAMA_LAZY_MODE_AUTO`: tensors over 4 GiB). It stays in the mmap'd GGUF
with `POSIX_MADV_RANDOM`, and prefill faults its rows in on demand.

- On FreeBSD each fault is a ZFS read (`recordsize=128K`, compression on,
  ARC capped at 8 GiB here). During a cold pp4096 the GPU is starved:
  `gpu_busy_percent` 21-67 % and sclk 1 000-1 950 MHz, against ~87 % and
  ~2 650 MHz in the TG phase: pp4096 at d=0 was 255 cold vs 530 warm. Once
  the pages are resident in the VM page cache, PP is full speed and stays so
  across processes.
- On Ubuntu (ext4) the same faults are cheap enough that the cold run loses 3 %.
- `--lazy-mode off` alone does not fix it under `--load-mode mmap`: the table
  is still mapped from the file, only the madvise changes, and FreeBSD's
  `MADV_WILLNEED` maps resident pages without starting I/O
  (`vm_map_madvise` → `vm_map_pmap_enter`). llama.cpp's `MAP_POPULATE` is
  `#ifdef __linux__`.
- **`--load-mode none --lazy-mode off` fixes it.** The table is read into
  RAM at load, prefill faults nothing, and a cold FreeBSD run is at full
  speed (0 GPU faults in dmesg). It even beats warm mmap by 5-7 %, while
  Ubuntu gains nothing from the same flags. The server's RSS then includes
  the table as anonymous memory (32.7 GB for Flash-Next).
- **What a cold ZFS prefill costs.** Two cold boots (stock kernel, IOMMU
  off), default mmap, one llama-bench pp4096 (warmup + 1 rep = 8 192 prefill
  tokens). DTrace on `zfs_freebsd_getpages`, disk bytes from
  `zpool iostat -Hp 1`, ARC from `kstat.zfs.misc.arcstats`:

  | prefill window          | ARC max 8 GiB (default) | ARC max 40 GiB |
  |-------------------------|------------------------:|---------------:|
  | pp4096                  | 247.9 | 278.6 |
  | `zfs_getpages` calls    | 142 619 | 143 374 |
  | pages installed         | 365 772 (1 429 MiB), 2.56/call | 385 661 (1 506 MiB), 2.69/call |
  | disk read               | 14 478 MiB, 116 530 ops of 127 KiB | 13 557 MiB, 109 196 ops of 127 KiB |
  | disk bytes / bytes installed | **10.1×** | **9.0×** |
  | ARC demand-data hit rate | 20.4 % | 27.4 % |
  | time in `zfs_getpages`  | 32.8 s of a 36 s window, 230 µs/call | 31.5 s of 35 s, 220 µs/call |
  | GPU busy, mean          | 38 % | 41 % |

  During load the same calls install 31.8 pages each (full 128 KiB
  records), because those mappings are not `MADV_RANDOM`. During prefill,
  with `MADV_RANDOM`, the fault handler asks for no read-behind or
  read-ahead (`vm_fault.c`, `behind = 0; ahead = 0`), and `zfs_getpages`
  reads the whole 128 KiB record to install ~2.6 pages of it.

  What this shows:
  - The amplification is ~10×, and it is **first-touch, not ARC
    thrashing**: a 40 GiB ARC barely changes it (9.0×, PP +12 %). One
    prefill touches ~110 000 different records and uses ~10 KiB of each.
  - The cost that matters is latency, not bytes: page-in time equals the
    wall time, so faults resolve one at a time (~220 µs each, bimodal
    16-31 µs ARC hits / 64-511 µs disk reads) and the GPU waits.
  - One-at-a-time is llama.cpp's choice, not FreeBSD's: ggml runs
    `GGML_OP_GET_ROWS` with `n_tasks = 1` (`ggml-cpu.c`, a FIXME says extra
    threads cost more than they gain under GPU offload). Both OSes therefore
    fault the table from a single thread.
  - Ubuntu, same cold run (page cache dropped, `/proc/vmstat` +
    `/proc/diskstats`): pp4096 525.4, prefill window 15 s, **845 MiB** read in
    125 213 ops of **6.9 KiB**, 1 888 major faults. About the same number of
    reads as FreeBSD (one per row touched), but ext4 reads a few KiB where
    ZFS must read and verify a whole 128 KiB record: 17× fewer bytes.
  - Verdict: no correctness bug. ZFS cannot read less than a record (the
    checksum and compression are per record), so random 4 KiB access to a
    file stored in 128 KiB records costs ~10× the bytes and a ~220 µs page-in
    each. A possible improvement, untested: `zfs_getpages` could install the
    rest of a record it has already read even under `MADV_RANDOM`, so later
    prefills warm faster. Practical levers: `--load-mode none`
    (what `llmsrv.sh` does) or a smaller `recordsize` on the model dataset
    (untested; costs sequential load throughput).

Ruled out as causes: the NPU kernel and amdiommu (same on stock with
`hw.amdiommu.enable=0`), Vulkan shader paths and CPU thread count.

## The GTT aperture caps model size

The hosts are the *same* machine (8 × 16 GB = 128 GB installed on both; FreeBSD's
`hw.physmem` 136.6 GB vs Linux's `MemTotal` 122.8 GB is a measurement-basis plus
`crashkernel=…128G-:4096M` difference, not less RAM). VRAM is 512 M on both, so
**all weights live in GTT, which is system RAM mapped for the GPU**. Measured
with Flash-Next UD-IQ4_XS (93.7 GB):

| host                    | GTT aperture | observed while loaded | reading |
|-------------------------|-------------:|----------------------:|---------|
| frwk-linux (default)    |      65.9 GB |            **66.4 GB**| pinned at the ceiling, starved |
| frwk-bsd                |     120000 MB|            **110 GB+**| allocated what the model wanted |
| frwk-linux (gttsize set)|     120000 MB|              69.6 GB  | free to allocate past the old ceiling |

At the default aperture the draft head could not load at **any** `--ctx-size`
(`radv/amdgpu: Not enough memory for command submission` →
`vk::Queue::submit: ErrorDeviceLost`). `llama-server`'s own RSS is **0.5 GB**
while GTT-used is 69.6 GB and `free` reports 67 GB used: GTT is billed to the
*GPU driver*, not the process, so `htop` shows tens of GB with nothing to
attribute them to. The aperture is not pre-reserved: with no server running
frwk-bsd reports `11G Wired, 69G Free` despite `gttsize: 120000`.

Linux config (frwk-bsd needs nothing, `hw.amdgpu.gttsize=120000` already):

```sh
# /etc/modprobe.d/amdgpu-gtt.conf      (CONFIG_DRM_AMDGPU=m, so modprobe.d is
options amdgpu gttsize=120000          #  correct; needs a reboot to take)
```

Both hosts then log `amdgpu: 120000M of GTT memory ready`; **that dmesg line is
the figure to quote.** `mem_info_gtt_total` says 125.8 GB and
`llama-bench --list-devices` says 120512 MiB for the same aperture.
Flash-Next IQ3_XXS peaked at ~54 GB of GTT; Qwen4's files are 51 GB. Both
hosts run with `gttsize=120000`, so neither was tested at the default
aperture.

### DANGER: `gttsize=120000` panicked the Linux kernel

```
BUG: unable to handle page fault for address: 0000000000004008
Oops: 0000 [#1] SMP NOPTI
CPU: 17 UID: 1000 PID: 15762 Comm: llama-server  Kdump: loaded  Tainted: G W
Hardware name: Framework Desktop (AMD Ryzen AI Max 300 Series)/FRANMFCP06, BIOS 03.06
RIP: 0010:ttm_resource_manager_next+0x130/0x370 [ttm]
kernel 7.0.0-31-generic
```

A near-NULL read inside **TTM's GTT resource-manager walk**, from `llama-server`,
at 6144 s uptime with ~70 GB of GTT resident while running Flash-Next IQ4_XS +
MTP. The host went down hard (ping answered; every userspace port closed). A
userspace process must not be able to panic the kernel: this is an amdgpu/TTM
bug. The crash dump (dmesg + memory image) is preserved on the host.

frwk-linux was recovered by upgrading to Ubuntu 26.04.1 and now **boots and runs
clean on the same kernel 7.0.0-31 with `gttsize=120000` still set**, so neither
the kernel version nor the aperture alone is sufficient: the panic needed the
~94 GB workload.

**frwk-bsd also loads `ttm.ko`**, ran the identical workload at the identical
`gttsize=120000`, and served for over an hour with 0 faults, so a 120 GB
aperture is not inherently unsafe; the fault is in the Linux TTM path.

## Method notes

- **On FreeBSD, warm the model or load it into RAM before llama-bench.**
  After a boot, an mmap'd llama-bench run reports the cold-start PP (half of
  warm). Pass `--load-mode none --lazy-mode off` (`bench-all.sh LOAD_FLAGS=`),
  or report the stage as cold.
- **`bench_model.py`'s `PP t/s` is not a prefill rate.** It is
  `prompt_tokens / ttft`, a TTFT derivative including request overhead, and it
  can rank the hosts opposite to `llama-bench`. Use `llama-bench pp4096` for
  prefill claims.
- **Mesa `fp16: dot2` is a minor-version gate, not "Mesa 26".** Mesa 26.2.x on
  frwk-bsd exposes `shaderMixedFloatDotProductFloat16AccFloat32` and takes
  different SPIR-V matmul/flash-attn shaders (`device->dot2_f16` in
  `ggml-vulkan.cpp`); frwk-linux on **26.0.8** reports `fp16: 1`. Check
  `llama-bench --list-devices` before blaming the OS for a PP gap.
- **Large models load slowly and log nothing while doing it.**
  `llama-server` binds its port and answers **HTTP 503 long before init
  completes**, so 503 proves only that the process is alive. Wait for 200 or for
  process death; never infer failure from silence.
- **After a kernel panic, the first console output you see is the *next* boot
  failing, not the crash.** Scroll to the lowest timestamp; the `Comm:` and
  `RIP:` lines on the original Oops name the culprit.
- **Draft acceptance must come from `--metrics`, not the log.** Scrape
  `llamacpp:spec_decode_num_{draft,accepted}_tokens_total` (and
  `..._per_pos_total`). The server's log line ends with `mean len = N`, so a
  naive `$NF` parse silently reports mean length as the acceptance ratio.

## Known crash signatures (FreeBSD `frwk-bsd`)

- **MTP draft path CPC write fault** (Mesa 26): dmesg shows `[gfxhub] page
  fault`, `Faulty UTCL2 client ID: CPC (0x5)`, `PERMISSION_FAULTS 0x5`,
  `RW 0x1` (a compute-queue write-permission fault), then `ring comp_1.x.0
  timeout` and `vk::Queue::submit: ErrorDeviceLost`. Usually the faulting
  server dies and the next start is fine; once it left `llama-server` stuck in
  `drm_suballoc_new` (state D, immune to `kill -9`), and only a reboot
  recovered the GPU. A faulting cold start reads draft acceptance 0.00000 and
  decodes *below* spec-off. 5 of 14 MTP starts failed on v1.0.0 (2026-12-04,
  dmesg logged the fault for 3), 0 of 10 on b13007; Ubuntu had none. This is
  DISTINCT from the ROCm CPF/MES-0x83 firmware bug (`CPF (0x4) /
  WALKER_ERROR 0x1`); do not conflate them. Watch acceptance on every cold
  start; if it reads 0.00000, restart or run `SPEC=0`.
- **Q8 cold-start GTT OOM** (Mesa 26): the first Q8 llama-bench or
  llama-server startup after boot occasionally fails with
  `vk::Device::allocateMemory: ErrorOutOfDeviceMemory` even though the model
  fits well inside the GTT pool. Retry once: the arena warms up and
  subsequent starts succeed. `bench-all.sh` retries llama-bench
  automatically; llama-server needs a manual restart if it hits this.
- **Do not set `RADV_DEBUG=zerovram`**: not needed on Mesa 26, and it crashed
  runs on Mesa 25 that succeeded without it.
- **Reload after a crash**: reboot rather than `kldunload amdgpu` +
  `kldload amdgpu`; the userspace Vulkan state does not fully recover from a
  driver reload.

## ROCm 7.2.4 dead-end (`frwk-linux`, 2026-07-07)

Every ROCm dispatch on gfx1151 faults ~1-2 s after warmup:

```
[gfxhub] page fault (src_id:0 ring:153 vmid:8 pasid:32770)
GCVM_L2_PROTECTION_FAULT_STATUS:0x00800932
Faulty UTCL2 client ID: CPF (0x4)
WALKER_ERROR: 0x1
PERMISSION_FAULTS: 0x3
```

**AMD firmware bug (MES 0x83)**. GPU wedged until reboot. Tracked in
[ROCm/ROCm#5890](https://github.com/ROCm/ROCm/issues/5890),
[#6186](https://github.com/ROCm/ROCm/issues/6186),
[#5724](https://github.com/ROCm/ROCm/issues/5724),
[#5534](https://github.com/ROCm/ROCm/issues/5534),
[#6146](https://github.com/ROCm/ROCm/issues/6146),
[Arch forum 310497](https://bbs.archlinux.org/viewtopic.php?id=310497).

Untested workarounds: `amdgpu.cwsr_enable=0` kernel cmdline; downgrade
linux-firmware-amdgpu to pre-MES-0x83; roll ROCm back to 7.1.

**Decision**: stay on Vulkan. Fully stable, ~2× faster than ROCm was.

## BIOS UMA frame-buffer carve-out

The BIOS "UMA frame buffer" (dedicated VRAM) setting reserves RAM for the GPU
before the OS boots; the OS never sees it. **Set it to the smallest value**
(512 MiB or "Auto"), then raise `gttsize` so the GPU can still map most of
RAM.

Measured on the HP ZBook (Ryzen AI MAX+ PRO 395), FreeBSD, Qwen4-35B-A3B Q8_0
with its MTP head, llama.cpp b13007, 2026-12-06:

| BIOS UMA setting | VRAM | GTT | OS RAM | Vulkan0 | pp4096 | tg128 | Total TPS, MTP N=2 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 32 GB (this BIOS's setting until then) | 32 768 MiB | 49 014 MiB (default) | 95.7 GiB | 81 782 MiB | 1094 | 43.96 | 50.9 |
| 512 MiB, `hw.amdgpu.gttsize=120000` | 512 MiB | 120 000 MiB | 127.2 GiB | 120 512 MiB | 1083 | 43.80 | 50.5 |

The speed is the same within noise; the gain is 32 GB of RAM back for the OS
and a larger GPU window. An earlier test on the same laptop, with a 64 GiB
carve-out and a 4-bit MoE of the time, measured 31 % faster prefill at
512 MiB; that penalty did not reproduce at 32 GB on this stack. The zbook's
remaining ~12 % prefill gap to frwk-bsd (1083 vs 1240) is unexplained; the
firmware power cap below is the untested suspect.

The HP BIOS option "Allow change of Dedicated Graphic Memory Configuration
from OS" lets OS tools (AMD Software: Adrenalin's "Variable Graphics
Memory", HP's BIOS tools) change this setting; leave it off so a Windows
boot cannot change it back.

## Firmware power cap (`platform_profile` on laptops)

HP firmware caps GPU PPT (Package Power Tracking, the SoC-wide power budget)
based on ACPI (Advanced Configuration and Power Interface)
`platform_profile`; Framework Desktop does not.

| Host / profile        | PPT avg | PPT p95 | PPT max | GPU max freq |
|-----------------------|--------:|--------:|--------:|-------------:|
| zbook `balanced`      |  40 W   |  40 W   |  59 W   | 2070 MHz     |
| zbook `performance`   |  69 W   |  70 W   |  70 W   | 2898 MHz     |
| frwk-linux `balanced` |  83 W   | 110 W   | 113 W   | 2900 MHz     |

On the zbook, `performance` gave +43 % PP over `balanced`. p95 = max on zbook
is a firmware cap, not thermal throttling. **For laptops, switch to
`performance`** before heavy PP:

```sh
echo performance | sudo tee /sys/firmware/acpi/platform_profile
for c in /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference; do
  echo performance | sudo tee "$c" > /dev/null
done
```

Revert to `balanced` when done: 70 W sustained on a laptop spins fans up and
kills battery. TG is unaffected (memory-bound).

## The mmproj (`VISION=1`) non-cost

A/B on `framework2` (2026-12-15, b13331, Qwen4-35B-A3B Q8_0 + MTP N=2,
ctx 262144, `bench_model.py -t 256 -r 2`, `llmsrv.sh` with `VISION=0|1`):

| VISION | prompt | TTFT ms | PP t/s | Total TPS | GTT loaded |
|---|---|---|---|---|---|
| 0 | 4k  | 3800  | 1057 | 55.9 | 44.29 GiB |
| 1 | 4k  | 3799  | 1057 | 56.2 | 45.10 GiB |
| 0 | 32k | 33238 | 991  | 52.3 | |
| 1 | 32k | 33195 | 992  | 52.2 | |

Text-only speed is identical within noise. MTP acceptance is bit-identical:
372/558 drafts accepted (pos0 249, pos1 123) in both runs. The only cost is
+0.81 GiB GTT for the projector. Hence `vision_default=1` for qwen4.
`flashnext` stays at 0: its mmproj is untested.

## The `--no-host` non-finding

A direct A/B on `frwk-linux` (2026-07-10, 3 reps each, a dense 27B and a MoE
at d=0 and d=32k) showed `--no-host 1` vs `--no-host 0` diverges by ≤ 0.6 % on
every workload: the flag is a **no-op** on this stack when the BIOS UMA
carve-out is small.

The real UMA-GTT finding is the carve-out size (see the BIOS section):
`--no-host` matters only if that carve-out is large enough to force the
staging path. With a small carve-out, the driver keeps everything in GTT
regardless of the flag. The default recipe drops `--no-host` accordingly.

## Pitfalls

- **`--cache-reuse N`** silently disabled on Qwen-family models (M-RoPE KV
  cache can't be position-shifted). Not a regression: the default prompt
  cache still gives a large warm-reuse speedup.
- **`-hf` auto-loads the multimodal projector** for VL-derived Qwen weights
  (Qwen4 and Flash-Next both ship one). Pass `--no-mmproj` for text-only.
- **`--reasoning-budget 0`** disables `<think>...</think>` for short mechanical
  tasks. Use `/no_think` inline instead when the savings are small.
- **`bench_model.py` warm-up populates the server prompt cache**: per-run
  TTFT is for cached re-eval. For cold prefill, hit `/v1/chat/completions`
  with curl and read `timings.prompt_n` / `timings.prompt_per_second`.

## Reproducing

```sh
# On each host (frwk-bsd, frwk-linux), a separate tree so ~/llama.cpp stays put:
git clone --depth 1 --branch b13331 https://github.com/ggml-org/llama.cpp ~/llama.cpp-b13331
cd ~/llama.cpp-b13331
# frwk-linux: . ~/vulkan/1.*/setup-env.sh first
# frwk-bsd: add -DCMAKE_MAKE_PROGRAM=/usr/local/bin/gmake
cmake -B build -DGGML_VULKAN=ON -DCMAKE_BUILD_TYPE=Release -DLLAMA_BUILD_TESTS=OFF
cmake --build build --config Release
# Then, from LLM/:
sh llmsrv.sh                   # MODEL=qwen4, the default
LLAMA_DIR=~/llama.cpp-b13331 ONLY=qwen4-q8 sh bench-all.sh   # full sweep; /tmp/bench-all.md + .jsonl
```

Model registry for `bench-all.sh` lives at the top of the script; add slots
there to bench new GGUFs.

### Harness features

`bench-all.sh` has a registry field (`ctx`) for per-slot `--ctx-size`
(**server stages only**: `llama-bench` has no such flag and prints usage,
reporting `crash` at every depth), sharded-GGUF support (pass shard `00001`,
llama.cpp opens the rest), `--metrics` plus `spec_metrics()` so a dead draft
head reads `0.00000` instead of passing as a merely-slow row, a quant-column
regex that handles `UD-IQ4_XS`-style names, `LOAD_FLAGS` for the load mode of
both llama-bench and llama-server (default: llama-bench `--load-mode mmap`;
current llama-bench rejects `--mmap 1`). Start it from a script file rather
than `ssh host 'STAGES=llama-bench sh bench-all.sh'`: the stray-process guard
(`pgrep -f 'llama-(server|cli|bench)'`) also matches a launching shell whose
command line holds `llama-bench`.
