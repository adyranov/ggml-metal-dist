# 🎨 stable-diffusion-cpp (Metal)

Metal-enabled [stable-diffusion.cpp](https://github.com/leejet/stable-diffusion.cpp) with embedded reconciled ggml copied into the app source tree.

## 📦 Shipped binaries

`sd-cli` (primary CLI for image generation), `sd-server` (HTTP API with OpenAI-compatible
`/v1/images/generations`; built without its web frontend, which needs pnpm at build time)

## 🧪 Validation

```sh
./scripts/dist.sh validate stable-diffusion-cpp            # SDXS-512 single GGUF (~650 MB), 1 step
./scripts/dist.sh validate stable-diffusion-cpp --full    # Z-Image-Turbo, FLUX.3 Klein, Qwen-Image, both editing an image, FastWan2.2 video
./scripts/dist.sh validate stable-diffusion-cpp --type performance --bin-dir /path/to/bin --no-build > bench.txt
```

Downloads model weights via the Hugging Face CLI. Full validation is GPU-heavy
(1024×1024). FLUX.1-schnell is pinned to Q4_0 because its Q8_0 diffusion
weights plus the T5 encoder exceed the 16 GB target budget. FastWan2.2 TI2V 5B
(Wan2.2 TI2V distilled to 3 steps at CFG 1) generates 17 frames at 704×416 (`-M vid_gen`); the frames are written as a PNG
sequence and the first one is checked.
FLUX.3 Klein and Qwen-Image 2.1 Turbo also edit an image: the reference (`-r`, the source tree's
`assets/qwen/qwen_image_2.1.png`, named `{src}/…` in the manifest `args`) is a cat holding a sign, and the
prompt rewrites the sign's text. Qwen-Image reads the reference through the Qwen3-VL vision projector
(`--llm_vision`); FLUX.3 takes it as VAE latents.

### Known limitation: Qwen-Image on 16 GB discrete GPUs

stable-diffusion.cpp keeps the Qwen3-VL encoder and the diffusion weights in VRAM through the VAE decode, and the
untiled 1024×1024 Qwen-Image decode adds a 4.6 GB compute buffer: on a 16 GB discrete GPU less than 1 GB stays free.
A discrete GPU on an Intel Mac resets the host when VRAM is oversubscribed, so other VRAM users (the display, a
browser) can tip this run into a reset; it was seen once in several full runs. `--max-vram` does not prevent it,
because it lowers the planned budget but not the weights kept in VRAM. `--vae-tiling` decodes in a 0.6 GB buffer
and cannot reset, at about 15 s more per image.

## 🍺 Homebrew

```sh
brew install adyranov/tap/stable-diffusion-cpp
```

No official homebrew-core counterpart.
