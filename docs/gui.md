# 🖥️ Browser UIs

Three of the tools serve their own web UI; nothing else needs installing. Start one, open its address, and stop it (Ctrl+C) before starting another: they do not share GPU memory, and one large model can fill 16 GB on its own.

| Tool | Start | Open | For |
| --- | --- | --- | --- |
| llama-cpp | `llama-server --models-dir ~/models/llm -ngl 999 -fa on` | <http://127.0.0.1:9931> | Chat with a model picker; image, PDF and audio attachments for models that accept them |
| stable-diffusion-cpp | `sd-server --model-dir ~/models/sd` | <http://127.0.0.1:1234> | Image and video generation |
| audio-cpp | `audiocpp_server --ui --ui-management --backend metal --models-root ~/models/audio` | <http://127.0.0.1:8080> | Speech to text, TTS and voice cloning, music, separation and diarization, with model downloads |

- `llama-server` started with `--models-dir` and no model runs as a router: it lists every GGUF in the folder and loads the one picked in the UI. A model with a vision or audio projector goes in its own subfolder, next to a file whose name starts with `mmproj`. Speech to text works there with Qwen3-ASR-1.7B and an audio attachment.
- `--ui-management` lets the UI browse the audio.cpp catalog, download models into `--models-root` and switch between them; without it the UI offers only the models a server config declares.

`llama-server` and `sd-server` also serve an OpenAI-style API on the same address, so a front end such as Open WebUI can use them; `audiocpp_server` has its own API.
