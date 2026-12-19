# 🎤 whisper-cpp (Metal)

Metal-enabled [whisper.cpp](https://github.com/ggml-org/whisper.cpp) with embedded patched ggml.

## 📦 Shipped binaries

`whisper-cli`, `whisper-bench`, `whisper-server`, `whisper-quantize`,
`whisper-vad-speech-segments`, `parakeet-cli`, `parakeet-quantize`

## 🧱 Runtime dependencies

None: patched ggml is statically linked into the shipped tools. The build sets
`-DWHISPER_SDL2=OFF`, so the microphone tools that need SDL2 (`whisper-stream`,
`whisper-command`, `whisper-talk-llama`, `whisper-lsp`) are not shipped.

## 🧪 Validation

```sh
./scripts/dist.sh validate whisper-cpp            # tiny.en (~75 MB) on samples/jfk.wav
./scripts/dist.sh validate whisper-cpp --full
./scripts/dist.sh validate whisper-cpp --type performance --bin-dir /path/to/bin --no-build > bench.txt
```

Requires `samples/jfk.wav` from the cloned source tree (or set `SAMPLE=`).

## 🍺 Homebrew

```sh
brew install adyranov/tap/whisper-cpp
```

Shares the name `whisper-cpp` with homebrew-core — install via the tap path.
Conflicts with the official formula.
