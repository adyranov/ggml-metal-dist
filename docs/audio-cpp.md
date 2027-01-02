# 🔊 audio.cpp (Metal)

Metal-enabled [audio.cpp](https://github.com/0xShug0/audio.cpp): one ggml runtime for speech recognition, diarization, TTS and voice cloning, music generation, source separation and other audio tasks across more than 150 model families.

## 📦 Shipped binaries

| Binary | Purpose |
| --- | --- |
| `audiocpp_cli` | One-shot CLI: `--task asr\|diar\|tts\|gen\|…` with `--family` and a GGUF `--model` |
| `audiocpp_server` | HTTP server; `--ui --ui-management` serves the embedded WebUI with model browsing and downloads |
| `audiocpp_gguf` | Converts and quantizes checkpoints to GGUF |

The build is a deployment build (`AUDIOCPP_DEPLOYMENT_BUILD=ON`): model specs are compiled in, so the binaries need no source tree at runtime.

## 🧱 Runtime dependencies

No Homebrew runtime dependencies. Models are GGUF files from [audio-cpp/audio.cpp-gguf](https://huggingface.co/audio-cpp/audio.cpp-gguf).

Kokoro and the other eSpeak-phonemized TTS families load the GPL-3.0 eSpeak-ng library at runtime and only when used, so it is not bundled. `brew install espeak-ng` puts it on the default search path (`/usr/local/lib` on Intel, `/opt/homebrew/lib` on Apple Silicon). For a library elsewhere, set `AUDIOCPP_ESPEAK_LIBRARY` to the dylib and, if its data is not in `../share/espeak-ng-data` next to it, `AUDIOCPP_ESPEAK_DATA` to the `espeak-ng-data` directory.

audio.cpp vendors ggml in-tree, so the manifest sets `"ggml_path": "external/ggml"` and source prep replaces that tree with this distribution's Metal-on-Intel fork. The app patches under `patches/audio-cpp/`:

- `0001-injected-ggml-api-compat.patch` (force-included `audiocpp_ggml_compat.h`) builds the ggml extensions audio.cpp's own ggml adds from upstream ops, so the stock fork serves it without a per-tool ggml.
- `0002-metal-performance.patch` keeps the Metal paths on the GPU and cuts load time: the Qwen3 audio tokenizer's residual vector quantization runs in the graph, Qwen3-TTS voice prompts and ACE-Step VAE decoding stay on Metal, OmniVoice uses flash attention, Sortformer takes recordings of any length, and weight loading uploads matching tensors directly and quantizes derived weights in parallel.

## 🧪 Validation

```sh
./scripts/dist.sh validate audio-cpp            # smoke: cohere-transcribe-2.0-nano ASR, sortformer diarization
./scripts/dist.sh validate audio-cpp --full     # full tier below
```

Full tier: parakeet-tdt-0.6b-v3, cohere-transcribe-2.0 and 2.0-nano, nemotron-3.5 streaming ASR, sortformer 4-speaker diarization, kokoro, qwen3-tts 1.7B voice cloning, omnivoice and Ming-3.0-TTS 0.5B TTS, and ACE-Step 1.5 turbo and ACE Music v1 Flash music generation.

ASR and diarization use `assets/resources/four_speaker_short.wav` (28 s, four speakers) from the cloned source tree, resampled to 16 kHz. Pass criteria: the transcript contains `solar forecast backup radios`, and diarization finds four speakers. TTS output is transcribed back with cohere-transcribe-2.0-nano and checked for `quick brown fox lazy dog`. Music generation must write a valid, non-silent WAV.

## 🍺 Homebrew

```sh
brew install adyranov/tap/audio-cpp
```

(Available after the first release that includes this tool.)
