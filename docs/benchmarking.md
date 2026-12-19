# 📊 Performance benchmarking

Performance validation is a local/manual measurement pipeline for all tools in [`manifest.json`](../manifest.json). Functional correctness remains a separate `build` validation step.

## 🚀 Run a benchmark

Build or validate the selected tool first, then run performance mode without rebuilding:

```sh
FORK=$HOME/src/ggml-metal-intel
SHA=$(git -C "$FORK" rev-parse HEAD)

GGML_SOURCE_DIR="$FORK" ./scripts/dist.sh validate llama-cpp \
  --type build --full --clean --expected-ggml-head "$SHA"

GGML_SOURCE_DIR="$FORK" ./scripts/dist.sh validate llama-cpp \
  --type performance --full \
  --bin-dir scripts/validate/work/llama-cpp/build/bin \
  --no-build --runs 5 --warmups 1 \
  --bench-output benchmarks/llama-fork.json
```

Use `--bench-mode cold` or `--bench-mode warm` to select one mode. With no mode flag, the adapter default applies. Run each revision in a clean validation work directory and keep model, device, thread, Metal, and workload settings identical for comparison.

## 🧪 All tools

The manifest declares performance pipelines for `ggml`, `llama-cpp`, `whisper-cpp`, `stable-diffusion-cpp`, `crispasr`, `transcribe-cpp`, `acestep-cpp`, and `omnivoice-cpp`.

```sh
./scripts/dist.sh validate all --type performance --full
```

All-mode discovers binaries through `PATH`. Use per-tool `--bin-dir` when binaries are staged in `scripts/validate/work/<tool>/build/bin` or a release archive.

Prefetch models before a long run when required:

```sh
./scripts/dist.sh prefetch <tool> --full
```

The Hugging Face cache follows `HF_HOME`, `HF_HUB_CACHE`, or `HUGGINGFACE_HUB_CACHE`. Set `HF_TOKEN` for gated models.

## 📐 Measurement contract

Adapters use the shared helpers in [`scripts/lib.sh`](../scripts/lib.sh) and the statistics core in [`scripts/benchmark.py`](../scripts/benchmark.py).

- **Cold:** Includes process or request initialization. Model downloads and staging remain outside the timed region.
- **Warm:** Requires a persistent process, server request, in-process loop, or native repeated-run mode. A tool without a valid warm path emits an explicit unsupported result; cold time is never relabeled as warm.
- **Samples:** `--runs N` controls measured repetitions. `--warmups N` controls untimed warmups where the adapter supports them.
- **Statistics:** Each valid series records raw samples, count, minimum, maximum, median, and p95. Percentiles use the deterministic linear-interpolation rule implemented by `benchmark.py`.
- **Metadata:** Results identify tool, model, mode, metric, unit, source ref, host, architecture, date, and workload identity.
- **Failure:** Missing binaries, invalid backend selection, failed output validation, missing timing, or empty sample sets are invalid measurements. Inspect warnings and artifacts instead of treating `n/a` as a performance result.

The stdout summary is suitable for review. `--bench-output PATH` writes the machine-readable artifact for A/B analysis. If omitted, the artifact is written below the validation work directory.

## 📋 Tool metrics

| Tool | Cold metric | Warm metric |
| --- | --- | --- |
| `ggml` | Operation wall time | Native `test-backend-ops` microseconds per run when available |
| `llama-cpp` | Prompt and generation throughput | Native repeated benchmark throughput when supported |
| `whisper-cpp` | Encode time | Explicit unsupported result when the pinned bench has no persistent mode |
| `stable-diffusion-cpp` | Seconds per image | Explicit unsupported result when the CLI cannot retain initialized state |
| `crispasr` | End-to-end wall time | Verbose stage timing and realtime ratio |
| `transcribe-cpp` | End-to-end transcription time | Explicit unsupported result at the pinned one-shot CLI |
| `acestep-cpp` | LM, synth, and total pipeline time | Explicit unsupported result unless model retention is provable |
| `omnivoice-cpp` | TTS time and real-time factor | TTS server or persistent-process timing when available |

## 🔍 Interpreting results

Compare median first, then p95 and raw samples. A median improvement with a worse p95 indicates variance or initialization instability. Compare cold measurements for user-visible startup latency and warm measurements for shared ggml kernel changes. Record the exact fork SHA, model files, architecture, GPU, macOS version, and benchmark controls with every result.

Performance runs are intentionally not part of pull-request or release CI. Use the same physical host and repeat the benchmark when evaluating a Metal fork change.

## 📚 Related docs

- [`ggml-metal-patch.md`](ggml-metal-patch.md) — Metal-specific tuning controls.
- [`llama-cpp.md`](llama-cpp.md), [`whisper-cpp.md`](whisper-cpp.md), and [`stable-diffusion-cpp.md`](stable-diffusion-cpp.md) — existing native benchmark workloads.
- [`crispasr.md`](crispasr.md), [`transcribe-cpp.md`](transcribe-cpp.md), [`acestep-cpp.md`](acestep-cpp.md), and [`omnivoice-cpp.md`](omnivoice-cpp.md) — application workloads and validation inputs.
