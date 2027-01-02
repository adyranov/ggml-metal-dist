# 📊 Benchmarking a ggml fork

[`scripts/fork.sh`](../scripts/fork.sh) is the local harness for a ggml fork checkout (default `../ggml` next to this repo; override with `--fork DIR`). It reuses `dist.sh validate`, the tool adapters under `scripts/validate/`, and the statistics core in [`scripts/benchmark.py`](../scripts/benchmark.py). Every command takes `--dry-run` (print the plan, build nothing) and `--help`.

## 🚀 Smoke and full

```sh
./scripts/fork.sh smoke                      # every manifest tool with a run pipeline
./scripts/fork.sh full --tools llama-cpp,ggml
```

Runs `GGML_SOURCE_DIR=<fork> ./scripts/dist.sh validate <tool> --type run --tier smoke|full` per tool. Builds stay incremental (no `--clean`, shared ccache), a failing tool does not stop the run, and the command prints one table of PASS/FAIL and wall seconds and exits nonzero if any tool failed. Models come from the Hugging Face cache (`HF_HOME`, `HF_HUB_CACHE`, `HF_TOKEN`).

## ⚡ A/B two variants

```sh
./scripts/fork.sh ab A B [--level ops|llama] [options]
```

A and B are fork refs (branch, tag, SHA; unpushed local branches work) or `WORKTREE`, the fork's working tree including uncommitted edits. `--env-a K=V` and `--env-b K=V` (repeatable) set env vars for one side only. When A and B are the same ref only the env differs, so one build serves both sides.

| Level | What runs | Metrics |
| --- | --- | --- |
| `ops` (default) | `test-backend-ops perf -b MTL0 -o <OP>` for `--ops` (default `MUL_MAT,MUL_MAT_ID,FLASH_ATTN_EXT`), optional `--filter` regex as `-p` | `us/run` (lower is better), `GFLOPS` (higher) per case |
| `llama` | `llama-bench -ngl 999 -fa <auto\|on\|off> -p 512 -n 128 -r <reps> -o json` per model | `pp512` and `tg128` t/s (higher) |

The `llama` level builds llama.cpp against each side's ggml (`dist.sh validate llama-cpp --type compile`) and defaults to one dense and one MoE model: `--models Muse-Glimmer-1.5-30B,MiniCPM5-15B-A2.5B` (any llama-cpp manifest model name). It takes `--fa` (default `auto`) and `--reps` (default 2).

Sides run interleaved over `--rounds R` (default 4): odd rounds A then B, even rounds B then A, per op or model, so thermal and background drift hits both sides alike.

```sh
# branch vs branch
./scripts/fork.sh ab metal-intel-mac idea/q5k-decode

# uncommitted edits vs a ref, one op family
./scripts/fork.sh ab metal-intel-mac WORKTREE --ops MUL_MAT --filter 'type_a=q4_K'

# env-only A/B, no second build
./scripts/fork.sh ab metal-intel-mac metal-intel-mac --env-b GGML_METAL_FA_SCALAR=1 --level llama
```

Sources and builds are cached under `bench-results/cache/`. A SHA is exported once with `git archive` into `<sha12>/src`; `WORKTREE` is rsynced into `worktree/src` (without `.git`, `/build/`, `/build-*/`) and rebuilt incrementally every run. Build dirs sit next to `src` and are reused.

## 📋 README report

```sh
./scripts/fork.sh report --host "Intel Mac, discrete AMD GPU (16 GB)"
./scripts/fork.sh report --host "..." --tools llama-cpp --runs 5
```

Builds each model-serving tool against the fork and runs `dist.sh validate <tool> --type performance --tier full`, one tool at a time, then rewrites the section per tool between `<!-- benchmarks:start -->` and `<!-- benchmarks:end -->` in `README.md` (`--readme FILE` for another file). `--host` is the hardware line above the table; it is never read from the machine. `llama-cpp` results are the median of `--runs` samples (default 3). The other tools run each workload once after one warm-up run (`--runs N` sets their samples too): the first run pays file-cache and shader-compile costs that later runs do not, and the later runs agree within 1–7%. Each section names the fork commit, date and samples it was measured with, so `--tools a,b` reruns only those tools and keeps the other tools' sections. A model without valid samples shows `failed`, and the command exits nonzero if a tool failed.

| Tool | Workload | Mode |
| --- | --- | --- |
| `llama-cpp` completion and MTP models | `llama-bench -p 512 -n 128`, t/s | warm: in-process repetitions |
| `llama-cpp` MTP models, also | greedy chat answer to the manifest prompt through `llama-server`, without and with MTP drafting (3 drafts, `--spec-draft-p-min 0.6`), t/s | warm: one server per setting, one unrecorded request first |
| `llama-cpp` vision, OCR, TTS, ASR, embedding and reranking models | one validation run, without the output check | cold, model load included |
| `stable-diffusion-cpp` | one image or video at the manifest size and steps | cold |
| `audio-cpp` | transcribe or diarize `assets/resources/four_speaker_short.wav`, speak one sentence, or generate one song | cold |

The `ggml` tool is left out: it measures single ops, not models. The per-tool JSON artifacts stay in `bench-results/report-<UTC>-<pid>/`.

Start a report with the GPU idle and cool. Right after the ggml test suite, decode measured 6-10% low (Gemma-4-26B-A4B tg128 125 vs 142 t/s). Right after the stable-diffusion-cpp models, the large audio-cpp models ran up to 3x slower (ACE-Step 28.6 vs 10.2 s). In either case, rerun the affected tools with `--tools`.

## 🔍 Reading the verdict

`benchmark.py ab results.jsonl` groups samples by case and metric, takes the per-side median and a robust spread (MAD / median), and reports the change of B against A in percent. The verdict is direction-aware:

| Verdict | Meaning |
| --- | --- |
| `better` | B improved on A: lower `us/run`, higher `GFLOPS` or t/s |
| `worse` | B regressed on A |
| `noise` | \|delta\| < max(1%, 2 x the larger spread) |

Rows are sorted by \|delta\|. Cases measured on only one side are counted as `skipped`. The exit status is 0 unless the input is invalid; a `worse` row does not fail the run. Re-run with more `--rounds` when a case sits near the noise threshold.

## 🗂️ Where results land

Each run writes `bench-results/<cmd>-<UTC>-<pid>/` (gitignored):

| File | Content |
| --- | --- |
| `manifest.json` | Snapshot of the manifest used for the run |
| `state.json` | Current phase, item, side, round, and timestamps (watch a long run) |
| `results.jsonl` | One line per sample: side, ref, sha, env, level, key, metric, unit, value |
| `ab.json`, `summary.txt` | `ab` verdict rows and the printed table |
| `logs/` | Build and per-step logs |

GPU work holds a `.gpu.lock/` directory at the repo root so only one validation or benchmark uses the GPU at a time. A stale lock (dead pid) is taken over; a live one is waited on with a message every 30 s.

## 🧪 Adapter performance modes

Tool adapters also run standalone, against binaries you built earlier:

```sh
./scripts/dist.sh validate llama-cpp --type performance --full \
  --bin-dir scripts/validate/work/llama-cpp/build/bin \
  --no-build --runs 5 --warmups 1 --bench-output benchmarks/llama-fork.json
```

- **Cold:** includes process or request initialization; model downloads stay outside the timed region.
- **Warm:** needs a persistent process or a native repeated-run mode; a tool without one reports an explicit unsupported result, never relabeled cold time.
- **Statistics:** each series records raw samples, count, min, max, median, and p95 (linear interpolation, see `benchmark.py`).
- **Failure:** missing binaries, wrong backend, missing timing, or empty samples are invalid measurements, not `n/a` results.
- **All tools:** `./scripts/dist.sh validate all --type performance --full` discovers binaries through `PATH`; use per-tool `--bin-dir` otherwise.

| Tool | Cold metric | Warm metric |
| --- | --- | --- |
| `ggml` | Operation wall time | Native `test-backend-ops` microseconds per run |
| `llama-cpp` | Prompt and generation throughput | Native repeated `llama-bench` throughput |
| `stable-diffusion-cpp`, `audio-cpp` | Per-image or per-run time | Explicit unsupported result unless state is retained |

Performance runs are not part of pull-request or release CI. Use the same physical host, and record the fork SHA, model files, GPU, and macOS version with every result.

## 📚 Related docs

- [`ggml-metal-patch.md`](ggml-metal-patch.md): Metal-specific tuning controls.
- [`llama-cpp.md`](llama-cpp.md), [`stable-diffusion-cpp.md`](stable-diffusion-cpp.md): native benchmark workloads.
- [`audio-cpp.md`](audio-cpp.md): application workloads and validation inputs.
