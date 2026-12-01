# Sophon-Realtime Colab Playground Plugin

A [Colab Playground](https://github.com/scarletkc/colab-playground) plugin that deploys [Sophon-Realtime-4B-Flash](https://github.com/adventists-ai/sophon-realtime) (`v1.6.3`) full-duplex voice chat on a Google Colab L4 GPU.

## Features

- **Fast Google Drive cache restore**: When Google Drive is enabled for the run, automatically extracts `sophon-4b-env.tar.zst` and `sophon-4b-weights.tar` from `MyDrive/<cache_dir>` (default `Sophon-Realtime-Cache`) in ~76 seconds; if no cache exists yet, installs & downloads once and saves the cache back to Drive.
- **Native local port forwarding (no external tunnel)**: Exposes the Chinese 16kHz `pcm_f32le` Web Voice UI (`8443`, `http`) and OpenAI-compatible Realtime API (`8000`, `openai`). Opening `http://127.0.0.1:8443` via Colab Playground's port forward grants browser microphone access natively.
- **L4 24GB VRAM tuned**: Ensures `stage_id: 0` (`0.55`) and `stage_id: 1` (`0.23`) fit comfortably on an L4 GPU (~18.3 / 22.5 GB).
- **Idle auto-stop friendly**: Keeps the VM heartbeat alive during installation/model loading, then stops touching it once ready so Colab Playground's idle-stop watchdog triggers normally when GPU usage drops to 0%.

## Install in Colab Playground

1. Open **Plugins** → **Install a plugin**.
2. Paste this repository URL:
   ```text
   https://github.com/wangdada8208/colab-plugin-sophon-realtime
   ```
3. Click **Check**, then **Install**.
4. Open **Sophon-Realtime Voice Chat** and click **Deploy** (defaults to L4 GPU, ports `8443` / `8000`). If `/content/drive/MyDrive/<cache_dir>` is already mounted on the runtime, it automatically restores the fast cache in ~76 seconds; otherwise it installs and downloads `Sophon-Realtime-4B-Flash` automatically.
5. Once **Ready**, forward the **Sophon Voice Web UI** endpoint (`8443`) and open `http://127.0.0.1:8443`.

## Ports

| Endpoint | Default VM Port | Path | Health Check |
| --- | --- | --- | --- |
| Voice Web UI | `8443` | `/` | `/` |
| Realtime API | `8000` | `/v1` | `/health` |

## What runs on the Colab VM

- Installs `zstd` via `apt-get` if missing.
- Restores `/content/sophon-realtime`, `/content/sophon-python`, and `/content/sophon-weights/Sophon-Realtime-4B-Flash` from Google Drive cache (or clones `adventists-ai/sophon-realtime@v1.6.3` and downloads `adventists-ai/Sophon-Realtime-4B-Flash` from Hugging Face on first run).
- Starts the vLLM-Omni Realtime backend on `127.0.0.1:<api_port>` and `sophon_web.py` on `127.0.0.1:<web_port>`.
