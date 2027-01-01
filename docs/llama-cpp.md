# 🦙 llama-cpp (Metal)

Metal-enabled [llama.cpp](https://github.com/ggml-org/llama.cpp) built from the pinned upstream ref with **embedded patched ggml** from the ggml fork (not the Homebrew `ggml` formula).

## 📦 Shipped binaries

`llama`, `llama-cli`, `llama-completion`, `llama-server`, `llama-bench`,
`llama-quantize`, `llama-gguf-split`, `llama-mtmd-cli`, `llama-imatrix`,
`llama-perplexity`, `llama-tokenize`, `llama-tts`, `llama-batched-bench`,
`llama-fit-params`, `ggml-metal-tuning`

`llama-server` also serves speech: `/v1/audio/speech` for the TTS models `llama-tts` runs, and
`/v1/audio/transcriptions` and `/v1/realtime` for audio-input models such as Qwen3-ASR.

## 🧱 Runtime dependencies

- **Embedded**: patched ggml is statically linked into the shipped tools
- **No HTTPS**: built with `-DLLAMA_OPENSSL=OFF`, so `-hf` and `--model-url` downloads and HTTPS serving are unavailable; fetch models with `hf download` and pass `-m`

## 🧪 Validation

```sh
./scripts/dist.sh validate llama-cpp                      # smoke (default)
./scripts/dist.sh validate llama-cpp --full
./scripts/dist.sh validate llama-cpp --full --bin-dir /path/to/bin --no-build
./scripts/dist.sh validate llama-cpp --type performance --bin-dir /path/to/bin --no-build > bench.txt
```

Smoke: Qwen3-0.6B Q4_K_M, chat mode, checks output contains "Paris"; Phonon 31M through `llama-tts`, checks for a WAV of at least 1 s. Full: Muse-Glimmer-1.5-30B (IQ3_XXS, a dense model with sliding-window attention; checks the product 391), Gemma-4-26B-A4B-it (QAT, a sparse MoE), MiniCPM5-15B-A2.5B (a sparse MoE that fits in VRAM) and Inkling-2-Mini (GSQ-RCO IQ3_S, a looped MoE coder) as completions; Gemma-4-12B-it (QAT Q4_0) reading a newspaper headline through `llama-mtmd-cli`; OvisOCR3-0.8B (Q8_0, a document OCR model) transcribing the same newspaper page, checked for words of the headline and the small body text (`--image-min-tokens 1024`: at the default the 640×488 page gets too few image tokens and the output loops); Qwen3-Embedding-0.6B through `llama-server --embedding` (a paraphrase must score closer than an unrelated sentence); Qwen3-Reranker-0.6B through `llama-server --reranking` (`/v1/rerank`; the relevant document must rank first); Qwen3-TTS-1.7B and ZONOS3-Mini through `llama-tts`, each WAV transcribed back by Qwen3-ASR-0.6B and checked for the spoken words; Qwen3-ASR-1.7B transcribing `tools/mtmd/test-2.mp3` through `llama-server`'s `/v1/audio/transcriptions`; Qwen4-35B-A3B (GSQ-RCO IQ3_XXS, fully in 16 GB of VRAM; its n-gram table is the manifest `shard`, linked in as the second split) with MTP drafting through `llama-server` (3 drafts, `--spec-draft-p-min 0.6`; drafted tokens must be accepted). Benchmark: `llama-bench` pp512/tg128 t/s per completion and MTP model; the vision, OCR, embedding, reranking, TTS and ASR models by the wall time of one run.

## ⚡ Speculative decoding

Models with an MTP head (Qwen4-35B-A3B, with its n-gram table in place as the second split) generate faster when the head drafts tokens for the main model to verify:

```sh
llama-server -m Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf -ngl 999 -fa on \
    --spec-type draft-mtp,ngram-mod --spec-draft-n-max 3 --spec-draft-p-min 0.6
```

`draft-mtp,ngram-mod` lets the MTP head draft and adds n-gram drafts where the output repeats the context, such as edits of code in the prompt. On an Intel Mac with a discrete AMD GPU (greedy, a fresh server per request, t/s):

| Workload | none | `draft-mtp` | `ngram-mod` | `draft-mtp,ngram-mod` |
|---|---|---|---|---|
| write a function (256 tokens) | 103 | 139 | 97 | 140 |
| explain in prose (256 tokens) | 101 | 89 | 100 | 87 |
| rename a function in a 6 KB file (1717 tokens) | 101 | 138 | 157 | 172 |

Running the MTP head costs about 12% on prose whatever `--spec-draft-p-min` is (0.6, 0.8 and 0.9 measure the same), so serve prose without speculation. More than 3 drafts gains nothing on code and loses on prose. N-gram drafting remembers earlier answers of the same server, so a repeated request drafts from its own previous output: benchmark it with a fresh server.

Models without an MTP head can still draft from the context alone. `--spec-type ngram-mod` speeds up output that copies the prompt, such as an edited file, and costs nothing where it finds no match (same setup, t/s, write a function / explain in prose / rename a function in a 6 KB file):

| Model | none | `ngram-mod` |
|---|---|---|
| Gemma-4-26B-A4B | 126 / 132 / 128 | 132 / 132 / **263** |
| MiniCPM5-15B-A2.5B | 175 / 177 / 170 | 176 / 178 / **314** |
| Inkling-2-Mini | 80 / 79 / 76 | 79 / 79 / **100** |
| Muse-Glimmer-1.5-30B | 36 / 36 / 35 | 36 / 36 / **79** |

The renamed files match with and without drafting (greedy decoding). Glimmer reasons even with `--reasoning off`; most of its rename is reasoning that copies the file.

A separate draft model does not pay on this GPU: verifying 2-4 drafted tokens costs 1.6-2.8x a single token of a dense model, and a DFlash drafter on Glimmer measured 28.4 against 35.8 t/s.

## 🎛️ Long prompts and long contexts

Measured with `llama-bench` on an Intel Mac with a discrete AMD GPU (16 GB):

- `-ub 1024` (default 512) reads long prompts faster on every MoE model of the suite: a 2048-token prompt 1529 → 1734 t/s on Gemma-4-26B-A4B, 851 → 922 on Inkling-2-Mini, 1883 → 2028 on MiniCPM5, 1183 → 1221 on Qwen4-35B-A3B. Short prompts are unchanged. `-ub 2048` is slower on Gemma and MiniCPM5 and erratic on Qwen4, whose weights leave little room in 16 GB.
- Generation slows as the context fills. Qwen4-35B-A3B keeps most of its speed (101 → 79 t/s at 32k tokens), as most of its layers keep no growing cache; Gemma-4-26B-A4B drops further (137 → 88 t/s at 16k, 71 at 32k), so for long agent sessions Qwen4 is faster from about 24k tokens on.
- `-ctk q8_0 -ctv q8_0` halves the KV cache, so more context fits, at 3–11% slower generation on short contexts and up to 5% faster at 32k tokens (Gemma: 71 → 72 t/s, Qwen4: 79 → 83 t/s).

## 🍺 Homebrew

```sh
brew install adyranov/tap/llama-cpp
```

Conflicts with official `llama.cpp` (`conflicts_with` + overlapping binaries).
Drop-in replacement: same command names (`llama-cli`, etc.).
