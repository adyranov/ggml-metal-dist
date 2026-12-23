# 🖥️ Browser UIs

Three of the tools serve their own web UI; nothing else needs installing. Start one, open its address, and stop it (Ctrl+C) before starting another: they do not share GPU memory, and one large model can fill 16 GB on its own.

| Tool | Start | Open | For |
| --- | --- | --- | --- |
| llama-cpp | `llama-server --models-dir ~/models/llm -ngl 999 -fa on` | <http://127.0.0.1:9931> | Chat with a model picker; image, PDF and audio attachments for models that accept them |
| stable-diffusion-cpp | `sd-server --model-dir ~/models/sd` | <http://127.0.0.1:1234> | Image and video generation |
| acestep-cpp | `ace-server --models ~/models/acestep --port 8085` | <http://127.0.0.1:8085> | Songs from a caption and lyrics |

- `llama-server` started with `--models-dir` and no model runs as a router: it lists every GGUF in the folder and loads the one picked in the UI. A model with a vision or audio projector goes in its own subfolder, next to a file whose name starts with `mmproj`. Speech to text works there with Qwen3-ASR-1.7B and an audio attachment.
- `ace-server` loads its models for each request and frees them afterwards, unless started with `--keep-loaded`.
- crispasr has no UI: `crispasr --server` serves `/v1/audio/transcriptions` and `/v1/audio/speech` for other apps.

`llama-server` and `sd-server` also serve an OpenAI-style API on the same address, so a front end such as Open WebUI can use them; `ace-server` has its own job API.
