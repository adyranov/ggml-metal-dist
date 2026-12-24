# 🚀 GGML Metal for macOS — GPU-accelerated AI/ML tools

**Metal (GPU) builds of popular `ggml`/`llama.cpp`-family AI tools for macOS.** A self-contained build, validation, and release pipeline that ships GPU-accelerated binaries for **local LLM inference, speech-to-text (ASR), text-to-speech (TTS) / voice cloning, image generation, and music generation** — all running on Apple's Metal backend instead of CPU.

Targets the broad Mac GPU range: **Apple Silicon (M-series)** and **Intel Macs with AMD Radeon discrete GPUs (including RDNA / RDNA2)**. Where upstream Metal support assumes Apple Silicon, the patched ggml fork aims to restore Metal on Intel + AMD Macs. All validation is best-effort and can't cover every GPU model.

**Self-contained:** clone this repo alone to build, validate, or cut releases. Upstream refs, the patched ggml fork, compatibility patches, and build flags live in [`manifest.json`](manifest.json).

## 📦 Repositories

This repo orchestrates Metal builds of these upstream projects (each pinned by `upstream_ref` in [`manifest.json`](manifest.json)):

| Repo | Role |
| --- | --- |
| [adyranov/ggml](https://github.com/adyranov/ggml) | Metal patch (`metal-intel-mac`), code only |
| [ggml-org/llama.cpp](https://github.com/ggml-org/llama.cpp) | LLM inference (`llama-cpp`) |
| [leejet/stable-diffusion.cpp](https://github.com/leejet/stable-diffusion.cpp) | Image generation (`stable-diffusion-cpp`) |
| [CrispStrobe/CrispASR](https://github.com/CrispStrobe/CrispASR) | Speech-to-text, diarization and TTS across many model families (`crispasr`) |
| [ServeurpersoCom/acestep.cpp](https://github.com/ServeurpersoCom/acestep.cpp) | Music generation (`acestep-cpp`) |

App compatibility patches live under `patches/<app>/`. The patched ggml fork internals are documented in [`docs/ggml-metal-patch.md`](docs/ggml-metal-patch.md).

## 📥 Install (end users)

Prebuilt, Metal-enabled binaries are published as [GitHub Release](https://github.com/adyranov/ggml-metal-dist/releases) assets after each release. Requires **macOS 26 (Tahoe) or newer**.

```sh
brew tap adyranov/tap
brew install adyranov/tap/llama-cpp              # llama.cpp
brew install adyranov/tap/stable-diffusion-cpp   # stable-diffusion.cpp
brew install adyranov/tap/crispasr               # CrispASR (speech-to-text, TTS)
brew install adyranov/tap/acestep-cpp            # acestep.cpp (music generation)
```

Per-tool details: [llama-cpp](docs/llama-cpp.md) · [stable-diffusion-cpp](docs/stable-diffusion-cpp.md) · [crispasr](docs/crispasr.md) · [acestep-cpp](docs/acestep-cpp.md).

## 🖥️ GPU compatibility & validation

Two Mac GPU families are targeted:

- **Apple Silicon (arm64)** — M-series unified-memory GPUs. The default, fully upstream-supported Metal path.
- **Intel Macs (x86_64) with AMD Radeon discrete GPUs** — RDNA2-class GPUs such as the Mac Pro (2019) MPX modules (Radeon Pro W6800X / W6800X Duo / W6900X) and eGPU / desktop Radeon RX 6000 cards (RX 6800, RX 6800 XT, RX 6900 XT, RX 6950 XT), as well as earlier RDNA and GCN Radeon Pro / RX parts. The `metal-intel-mac` ggml fork is meant to restore Metal acceleration that upstream gates behind Apple Silicon.

Validation builds each tool from its pinned upstream ref, runs a real inference workload on the GPU, and asserts the output (transcript text, generated image, or a valid audio WAV) — confirming the kernels actually execute on Metal rather than silently falling back to CPU.

All validation is best-effort and can't cover the full spectrum of Mac GPUs. Any given GPU model — Apple Silicon or Intel + AMD, and older or less common Radeon parts in particular — may not have been exercised directly: it may work, but isn't guaranteed.

## 📊 Benchmarks

Every model of the full validation tier, built against the `metal-intel-mac` ggml fork and run on the GPU. LLMs report `llama-bench` prompt processing (512 tokens) and generation (128 tokens) throughput, and MTP models also a chat answer's speed without and with speculative drafting; every other row is the end-to-end wall time of one run, model load included. How the numbers are produced: [`docs/benchmarking.md`](docs/benchmarking.md#-readme-report).

<!-- benchmarks:start -->

Intel Mac, discrete AMD GPU (16 GB). Regenerate with `./scripts/fork.sh report`; `--tools a,b` reruns only those tools.

| Tool | Model | File | Workload | Result | Measured |
| --- | --- | --- | --- | --- | --- |
| llama-cpp | Muse-Glimmer-1.5-30B | `Muse-Glimmer-1.5-30B-IQ3_XXS.gguf` | pp512 / tg128 | 275 / 37.8 t/s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Gemma-4-26B-A4B-it | `gemma-4-26B-A4B-it-qat-UD-Q4_K_XL.gguf` | pp512 / tg128 | 1625 / 139.2 t/s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | MiniCPM5-15B-A2.5B | `MiniCPM5-15B-A2.5B-Q4_K_M.gguf` | pp512 / tg128 | 1943 / 191.4 t/s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Gemma-4-12B-it-vision | `gemma-4-12b-it-qat-q4_0.gguf` | describe an image | 7.5 s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | OvisOCR3-0.8B | `OvisOCR3.Q8_0.gguf` | read a newspaper page | 3.4 s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Qwen3-Embedding-0.6B | `Qwen3-Embedding-0.6B-Q8_0.gguf` | embed three sentences | 2.2 s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Qwen3-Reranker-0.6B | `qwen3-reranker-0.6b-q8_0.gguf` | rank three documents | 2.2 s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Qwen4-35B-A3B | `Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf` | pp512 / tg128; 256-token chat answer, without / with MTP | 1154 / 99.3; 64 / 121 t/s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Inkling-2-Mini | `Inkling-2-Mini-GSQ-RCO-IQ3_S.gguf` | pp512 / tg128 | 911 / 77.2 t/s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Qwen3-TTS-1.7B | `Qwen3-TTS-12Hz-1.7B-Base-Q4_K_M.gguf` | speak one sentence | 2.5 s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | ZONOS3-Mini | `ZONOS3-Mini-Q8_0.gguf` | speak one sentence | 1.5 s | `1431d97953ed` 2026-12-24, median of 3 runs |
| llama-cpp | Qwen3-ASR-1.7B | `Qwen3-ASR-1.7B-Q8_0.gguf` | transcribe a clip | 3.1 s | `1431d97953ed` 2026-12-24, median of 3 runs |
| stable-diffusion-cpp | z-image-turbo | `z_image_turbo-Q8_0.gguf` | 1024x1024 image, 8 steps | 44.2 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| stable-diffusion-cpp | flux3-image-klein | `flux3-image-klein-Q8_0.gguf` | 1024x1024 image, 16 steps | 57.1 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| stable-diffusion-cpp | flux3-image-klein-edit | `flux3-image-klein-Q8_0.gguf` | 1024x1024 image edit, 16 steps | 118.4 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| stable-diffusion-cpp | qwen-image-2.1-turbo | `qwen-image-2.1-turbo-Q4_K_M.gguf` | 1024x1024 image, 8 steps | 50.3 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| stable-diffusion-cpp | qwen-image-2.1-turbo-edit | `qwen-image-2.1-turbo-Q4_K_M.gguf` | 1024x1024 image edit, 8 steps | 69.8 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| stable-diffusion-cpp | fastwan2.2-ti2v-5b | `FastWan2.2-TI2V-5B-q8_0.gguf` | 704x416 video, 3 steps | 21.4 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | parakeet-tdt-0.6b-v3 | `parakeet-tdt-0.6b-v3-q4_k.gguf` | transcribe jfk.wav (11 s) | 0.77 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | cohere-transcribe-2.0 | `cohere-transcribe-2-q4_k.gguf` | transcribe jfk.wav (11 s) | 0.73 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | whisper-large-v3-turbo | `ggml-large-v3-turbo.bin` | transcribe jfk.wav (11 s) | 1.58 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | cohere-transcribe-2.0-nano | `cohere-transcribe-2-nano-q8_0.gguf` | transcribe jfk.wav (11 s) | 0.48 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | nemotron-3.5-asr-streaming-0.6b | `nemotron-3.5-asr-streaming-0.6b-q8_0.gguf` | transcribe jfk.wav (11 s) | 1.10 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | parakeet-tdt-0.6b-v3-diarize | `parakeet-tdt-0.6b-v3-q4_k.gguf` | transcribe jfk.wav (11 s) | 0.78 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | kokoro-82m | `kokoro-82m-q8_0.gguf` | speak one sentence | 1.32 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | qwen3-tts-1.7b | `qwen3-tts-12hz-1.7b-base-q8_0.gguf` | speak one sentence | 1.78 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| crispasr | omnivoice | `omnivoice-q8_0.gguf` | speak one sentence | 2.11 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |
| acestep-cpp | acestep-turbo-4B | `acestep-v15-turbo-Q8_0.gguf` | 60 s song, 8 steps | 18 s | `1431d97953ed` 2026-12-24, 1 run after 1 warm-up |

<!-- benchmarks:end -->

## 🧰 Prerequisites (build & develop)

| Need it for | Install |
| --- | --- |
| Compiling (all tools) | Xcode Command Line Tools (`xcode-select --install`), CMake, Git |
| Build deps | `cmake` |
| Running validation | Python 3, Hugging Face CLI — `pip install 'huggingface_hub[cli]'` |
| Linting (dev) | [mise](https://mise.jdx.dev/) — installs [prek](https://github.com/j178/prek) |
| Runtime (any tool) | macOS 26 (Tahoe)+ |

Exact per-tool dependencies are declared in [`manifest.json`](manifest.json) and installed automatically in CI.

## 🚀 Quick start (developers)

```sh
# Smoke all tools by default (or pass a tool name for one)
./scripts/dist.sh validate

# Build release artifact (use the git tag you will push as VERSION)
VERSION=v26.6.0
./scripts/dist.sh build llama-cpp --arch "$(uname -m)" --version "$VERSION"
```

See `./scripts/dist.sh` (no args) for all subcommands: `plan-ci`, `plan-release`, `reconcile-ggml`, `prefetch`, `validate`, `build`, `publish-release`.

Working on a local ggml fork checkout? `./scripts/fork.sh smoke|full` build-validates every tool against it, and `./scripts/fork.sh ab A B` benchmarks two fork variants side by side. See [`docs/benchmarking.md`](docs/benchmarking.md).

## 🏷️ Versioning

Releases use CalVer: **`vYY.M.BUILD`** (e.g. `v26.6.0`). Version numbers come from git tags only — they are not stored in `manifest.json`. Release CI is triggered manually via `workflow_dispatch`.

## 🧑‍💻 Developer setup

Run the same linters locally as CI with [prek](https://github.com/j178/prek), installed by mise:

```sh
mise run setup   # install tools and the pre-commit and commit-msg hooks
mise run lint    # optional: run all hooks once
```

Hooks cover shellcheck, shfmt, ruff, yamlfmt, yamllint, actionlint, zizmor, gitleaks, typos, editorconfig-checker, and markdownlint; commit messages must be conventional and carry no AI attribution.
[Renovate](https://docs.renovatebot.com/) bumps pre-commit hooks and GitHub Actions in grouped monthly PRs (see [`.github/renovate.json5`](.github/renovate.json5)).

## 📚 Documentation

See [`docs/README.md`](docs/README.md). AI agent rules: [`AGENTS.md`](AGENTS.md) (root) with nested files under `scripts/`, `docs/`, and `.github/workflows/`.
