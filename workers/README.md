# Cloudiy Workers

This directory holds every worker image **this repository can build**. Four of
them, no more — the catalog in `crates/cloudiy/manifests/` announces many other
`ghcr.io/cloudiy-cloud/worker-*` images that have no recipe here yet; those
manifests carry `status: planned` and the executor refuses them before quoting
or charging (see `unavailable_reason` in `gateway.rs`).

| Image | Host | Port | API | State |
|-------|------|------|-----|-------|
| `ghcr.io/cloudiy-cloud/worker-sdxl:latest` | GPU | 7860 | `/sdapi/v1/txt2img`, `/sdapi/v1/img2img` | Built and published. Stable Diffusion (AUTOMATIC1111 webui, API-only), backs `sdxl`. |
| `ghcr.io/cloudiy-cloud/worker-ltx:latest` | GPU | 7861 | `POST /generate` → writes `<id>.mp4` to `/out` | Built and published. LTX-Video text-to-video, backs `ltx`. |
| `ghcr.io/cloudiy-cloud/worker-tts:latest` | CPU | 8000→9978 | `POST /tts {"text"}` → `{"wav_b64"}` | Built and published. Piper text-to-speech, backs `chatterbox`. |
| `ghcr.io/cloudiy-cloud/worker-audio:latest` | CPU | — | (text-to-audio) | Built and published, but **no catalog entry points at it** — there is no `stable-audio` manifest, so nothing can request it today. |
| `onerahmet/openai-whisper-asr-webservice` | CPU | 9000→9977 | `POST /asr` (multipart `audio_file`) | Third-party public image, not built here. Backs `whisper-ep` and works today. Model size via `CLOUDIY_WHISPER_MODEL=tiny\|base\|small\|medium\|large-v3` (default `base`); changing it recreates the worker on the next call. |

Publishing is done by `.github/workflows/publish-workers.yml`, which pushes to
`ghcr.io/${{ github.repository_owner }}` and pins the resulting digests into
`crates/cloudiy/worker_digests.json`. **A freshly published package is private
by default** — until it is made public in the organization's package settings,
another provider pulling it gets a registry `denied`.

`worker-sdxl` and `worker-ltx` are **GPU-only**: they need a Linux host with an
NVIDIA GPU and the NVIDIA Container Toolkit, and must run with `--gpus all`.
They will not run on macOS or a CPU-only host. `worker-tts` and `worker-audio`
are CPU images, so any provider can serve them.

## Directory layout

```
workers/
├── sdxl/
│   ├── Dockerfile     # CUDA base + AUTOMATIC1111 webui (--api --listen --port 7860 --nowebui)
│   └── launch.sh      # optional checkpoint download, then boots the API server
├── ltx/
│   ├── Dockerfile     # CUDA base + diffusers LTXPipeline + FastAPI wrapper
│   └── server.py      # FastAPI server on :7861, writes /out/<id>.mp4
├── tts/               # CPU — Piper text-to-speech
└── audio/             # CPU — MusicGen-small text-to-audio
```

Adding a worker means adding a directory here **and** listing its name in
`publish-workers.yml`; a manifest alone only announces one.

## Building & publishing (HUMAN steps)

Publishing images to GHCR and running them on GPU hardware are **human steps** — they
require GPU hardware, a registry you control, and moving large images around.

Two ways to build & push:

1. **Locally** with the helper script (requires `docker login ghcr.io` first):
   ```bash
   export GHCR_PAT=<github PAT with write:packages>
   echo "$GHCR_PAT" | docker login ghcr.io -u <github-username> --password-stdin
   ./scripts/build-workers.sh
   ```

2. **Via CI** — `.github/workflows/publish-workers.yml` builds and pushes using
   the repo's `GITHUB_TOKEN`, then commits the resulting digests. Either push a
   tag matching `workers-v*`:
   ```bash
   git tag workers-v0.1.0
   git push origin workers-v0.1.0
   ```
   or dispatch it for a subset (the input is space-separated; default is all
   four):
   ```bash
   gh workflow run publish-workers.yml -f workers="tts audio"
   ```

## Testing locally (on a Linux + NVIDIA host)

```bash
# Image worker
docker run --gpus all -p 7860:7860 ghcr.io/cloudiy-cloud/worker-sdxl:latest
# then:  curl -X POST localhost:7860/sdapi/v1/txt2img -d '{"prompt":"a cat","steps":20}'

# Video worker (mount an /out volume so you can retrieve the mp4)
docker run --gpus all -p 7861:7861 -v "$PWD/out:/out" ghcr.io/cloudiy-cloud/worker-ltx:latest
# then:  curl -X POST localhost:7861/generate -d '{"prompt":"a rocket launch"}'
```

## Model weights

- **sdxl**: no checkpoint is baked in. Mount one at
  `/app/models/Stable-diffusion` or set `DOWNLOAD_MODEL_URL` to a `.safetensors` URL
  (fetched at boot). Recommended: SDXL base 1.0.
- **ltx**: weights (`Lightricks/LTX-Video`) are pulled from HuggingFace on first
  request. Mount a volume at `/root/.cache/huggingface` to persist the cache.

## Provider hardening (applied to every worker container)

The gateway runs each worker with a reduced blast radius so a compromised model
or prompt can't easily pivot on the host:

- `--cap-drop ALL` (no Linux capabilities), `--security-opt no-new-privileges`
  (no setuid escalation), `--pids-limit 512` (anti fork-bomb).
- `--memory` cap on every worker (host RAM can't be exhausted). The text
  worker also runs with a **read-only root filesystem** (`--read-only`), its
  only writable surfaces being the model volume and a `--tmpfs /tmp`, so a
  compromised model can't tamper with the image. The GPU workers aren't
  read-only yet (the webui / HF cache write to several paths) — tune per image
  when validating on a GPU node.
- Input caps: prompts are bounded (16 KB) and text generation is capped
  (`num_predict`), plus per-request timeouts, so one call can't pin the GPU.
- Per-consumer rate limit on the provider path (30 endpoint runs / 60 s per
  wallet identity) against flooding / cost-grief.
- **Supply chain — pin images by digest.** Each worker image is overridable by
  env so you can pin a reviewed digest without recompiling:
  `CLOUDIY_OLLAMA_IMAGE`, `CLOUDIY_IMAGE_WORKER`, `CLOUDIY_VIDEO_WORKER`
  (e.g. `ollama/ollama@sha256:…`). Set `CLOUDIY_REQUIRE_PINNED_IMAGES=1` to
  **fail closed** — refuse any worker image that isn't `@sha256:`-pinned, so a
  repointed `:latest` tag can't slip a malicious image in.
- **Seccomp.** Docker's default seccomp profile is always in force (we never
  pass `unconfined`). Supply `CLOUDIY_SECCOMP_PROFILE=/path/to/profile.json` to
  apply a stricter, validated profile of your own (test it against the GPU/CUDA
  workers first — an over-tight profile breaks them).
- **Signature verification (cosign).** Set `CLOUDIY_COSIGN_VERIFY=1` to verify
  each worker image's signature before it runs (fail closed). Configure a key
  (`CLOUDIY_COSIGN_KEY`) or keyless (`CLOUDIY_COSIGN_IDENTITY` +
  `CLOUDIY_COSIGN_ISSUER`). Requires the `cosign` binary and signed images;
  pairs with digest pinning (pin *what* runs, verify *who* signed it).
- **Non-root user (opt-in).** `CLOUDIY_WORKER_USER=1000:1000` runs workers as a
  non-root UID. Off by default because several images assume root (they write
  to `/root`, the HF cache, …); enable only with an image and volumes prepared
  for that UID.
- **Egress-less serving** with `CLOUDIY_WORKER_NO_EGRESS=1`: workers run on a
  dedicated `--internal` Docker network (`cloudiy-sealed`) with **no outbound**
  (no exfil/callback), while the gateway can still reach the container's
  published port (unlike `--network none`, which also cuts the gateway off).
  The text worker caches models in a persistent volume
  (`cloudiy-ollama-models`); a pull needs egress, so **warm each model once
  without the flag** (or bake weights), then enable sealed serving — the
  weights persist. A sealed run for an un-warmed model fails with a clear
  message instead of hanging.

## Going live end-to-end (what's code vs. what's yours to run)

The software path is now wired; the remaining steps need your infra:

1. **Publish the worker images** (human): build & push `worker-sdxl`, `worker-ltx`
   (and, when built, the audio/tts/whisper images) to a registry the serving node
   can pull. See "Building & publishing" above.
2. **Run a serving node** (human): on a Linux + NVIDIA host,
   `cloudiy share --require-payment --rpc-url <solana-rpc>`. It serves model
   endpoints over iroh and **admits each run through the x402/escrow gate** — an
   endpoint run is now paid and signed exactly like a kernel job
   (`core::run_endpoint_guarded` → `authorize` → `serve_endpoint` → `signed_response`).
3. **Route runs to that node**: the gateway's `POST /api/endpoint` accepts an
   optional `to` (the provider's EndpointId) and `payment`; with `to` set it
   dispatches `proto::Request::RunEndpoint` over iroh to that provider (payment
   enforced there) instead of running on the gateway host. Without `to`, the
   model runs on the local gateway (free, for solo/dev use).
4. **Point the browser at a gateway**: the UI reads `?gw=<url>` (persisted) or
   defaults to the local gateway. **Do not** expose the gateway itself to the
   public internet — it holds the machine identity and is deliberately
   loopback-only (`guard_local_origin`, anti-CSRF/rebinding). Public reach is:
   browser → local `cloudiy os` (loopback) → iroh → remote provider (step 3),
   not a CORS-opened gateway.
