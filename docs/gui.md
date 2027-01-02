# 🖥️ Browser UI

`ggml-metal-studio` puts the three tools behind one page: chat, images, video, speech and transcription in [llama-swap](https://github.com/mostlygeek/llama-swap)'s playground, and the rest of audio.cpp (music, voice cloning, separation, diarization, model downloads) in audio.cpp's own UI. Picking a model starts its server and stops the one before, so one model at a time holds the GPU.

```sh
brew install mostlygeek/llama-swap/llama-swap adyranov/tap/ggml-metal-studio
ggml-metal-studio list                  # validated models, and which are downloaded
ggml-metal-studio pull z-image-turbo    # download one (needs the hf CLI or uv)
ggml-metal-studio                       # open http://127.0.0.1:8080/
```

The three tools come with `ggml-metal-studio`. llama-swap is named too because Homebrew loads a formula from another tap only once it is trusted; naming it taps `mostlygeek/llama-swap` and trusts that formula.

| Page | For |
| --- | --- |
| <http://127.0.0.1:8080/> | llama-swap: Chat, Images, Videos (choose `SD.cpp`), Speech, Transcription, and the model list |
| <http://127.0.0.1:8080/audiocpp/> | audio.cpp with model management: every task, including music, and the audio.cpp catalog |
| `http://127.0.0.1:8080/upstream/<model>/` | the server of one model; for an audio.cpp model, its UI with that model loaded |

- The models are the ones [manifest.json](../manifest.json) validates, with the same flags, and their files are read from the Hugging Face cache (`HF_HUB_CACHE`, `HF_HOME`, or `~/.cache/huggingface/hub`), so models fetched by validation are not downloaded again. `pull` adds them there and rewrites the config; a running `ggml-metal-studio` picks it up.
- The config is `~/.config/ggml-metal-studio/config.yaml` (`$XDG_CONFIG_HOME/ggml-metal-studio/` when set; `--config FILE` picks another), rewritten from the manifest and the cache on every start, `pull` and `config`, so edits to it do not last. It is a llama-swap config: to change it, copy it and run the copy with `llama-swap -config COPY -listen 127.0.0.1:8080 -watch-config`.
- `ggml-metal-studio serve --listen 127.0.0.1:9090` serves the UI on another port; plain `ggml-metal-studio` listens on 127.0.0.1:8080. The model servers behind it get ports from llama-swap. `0.0.0.0:PORT` opens the UI to the network, without a login.
- Chat models start with all layers on the GPU and no fixed context: `llama-server` sizes the context to fit the memory left. Models that need a voice reference (Qwen3-TTS base) get it from the audio.cpp page.
- TTS models through `llama-tts`, embedding and reranking models, the image edit entries, and manifest entries marked `"studio": false` (the small smoke-test models) are not listed; the edit models are the image models, which take a reference image from the Images settings.
- Kokoro needs eSpeak-ng; see [audio-cpp.md](audio-cpp.md).

## Without ggml-metal-studio

Each tool can also be run on its own; stop one (Ctrl+C) before starting another.

| Tool | Start | Open | UI |
| --- | --- | --- | --- |
| llama-cpp | `llama-server --models-dir ~/models/llm -ngl 999 -fa on` | <http://127.0.0.1:9931> | Chat with a model picker; image, PDF and audio attachments for models that accept them |
| audio-cpp | `audiocpp_server --ui --ui-management --backend metal --models-root ~/models/audio` | <http://127.0.0.1:8080> | Every audio.cpp task, with model downloads |
| stable-diffusion-cpp | `sd-server --diffusion-model … --listen-port 8368` | API only | The release builds `sd-server` without its web frontend; use it through ggml-metal-studio or its API |

`llama-server` started with `--models-dir` and no model runs as a router: it lists every GGUF in the folder and loads the one picked in the UI. A model with a vision or audio projector goes in its own subfolder, next to a file whose name starts with `mmproj`.
