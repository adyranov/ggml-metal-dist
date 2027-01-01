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

## ⚡ Step caching

`--cache-mode taylorseer --cache-option warmup=6` predicts some denoising steps instead of running the model, once the first six have run. FLUX.3 Klein at 1024×1024, 16 steps, on an Intel Mac with a discrete AMD GPU (sampling time; SSIM of the image against the uncached one):

| `--cache-mode` | Steps skipped | Sampling | SSIM |
|---|---|---|---|
| none | 0 | 53-56 s | 1 |
| `taylorseer` | 3 | 42-45 s | 0.984 |
| `taylorseer`, `warmup=6` | 4 | 40 s | 0.963 |
| `taylorseer`, `warmup=4` | 5 | 37 s | 0.942 |
| `spectrum`, `warmup=8` | 4 | 41 s | 0.949 |
| `easycache` | 5 | 40 s | 0.892 |
| `cache-dit`, `dbcache` | 1 | 51 s | 0.99 |

The taylorseer threshold (0.08 to 0.16) changes nothing, as the warm-up sets how many steps can be skipped. The same setting on the other models (taylorseer, SSIM against the uncached image):

| Model | Steps | Setting | Sampling | SSIM |
|---|---|---|---|---|
| FLUX.3 Klein, editing an image | 16 | `warmup=6` | 138 → 88 s | 0.998, the same edit |
| Qwen-Image 2.1 Turbo | 8 | `warmup=4` | 46 → 40 s | 0.971 |
| Z-Image-Turbo | 8 | `warmup=4` | 44 → 38 s | 0.954 |

`warmup=3` on the 8-step models drops below SSIM 0.95 (0.940 and 0.908). FastWan runs 3 steps and was not measured.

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
