# Sophon-Realtime Colab Playground Plugin

A [Colab Playground](https://github.com/scarletkc/colab-playground) plugin that deploys [Sophon-Realtime-4B-Flash](https://github.com/adventists-ai/sophon-realtime) (`v1.6.3`) full-duplex voice chat on a Google Colab L4 GPU, with a polished **智子 × chief 语音幕僚控制台** that can delegate backend questions to your own chief bridge.

## What is new in v0.3.0

- **chief voice console**: A redesigned Chinese console with a large call button, live microphone level, clear conversation timeline, voice selection, collapsible settings, and collapsible protocol logs.
- **Fast chief channel**: Four one-click cards (`全盘体检`, `磁盘与服务`, `所有 Bot 进度`, `待办 Items`) plus a direct text command box. Replies show latency and the backend tier (`快通道`, `chief 大脑`, or `后台转交`).
- **Dual-channel delegation**:
  - Channel A handles native `session.delegation.created` events and posts them to `<bridge-url>/api/delegate`.
  - Channel B watches the real-time input transcript. If the 4B model misses a delegation, the browser detects chief/status/task intent after a short pause, waits briefly for the native channel, then calls the same bridge itself. Duplicate sends are cooled down for 8 seconds.
- **One-click zero-friction configuration**: Open the console with `#bridge=<urlencoded-bridge-url>&token=<urlencoded-token>` in the URL hash. The page stores both values in `localStorage`, immediately removes the token from the address bar with `history.replaceState`, and pings the bridge automatically.
- **L4 VRAM protection**: The small `Qwen/Qwen3-ASR-0.6B-hf` model is pre-downloaded with `hf_transfer`. If the GPU ASR start fails with an out-of-memory error, the gateway is retried with an empty CUDA device so the 0.6B ASR runs on CPU with zero VRAM use.
- **Colab-safe bootstrapper**: `worker.sh` stays a small download-and-run bootstrapper, avoiding large Colab Jupyter WebSocket frames; the full logic lives in `scripts/run.sh`.

## Features

- **Fast Google Drive cache restore**: When Google Drive is enabled for the run, automatically extracts `sophon-4b-env.tar.zst` and `sophon-4b-weights.tar` from `MyDrive/<cache_dir>` (default `Sophon-Realtime-Cache`) in about 76 seconds; if no cache exists yet, installs and downloads once and saves the cache back to Drive.
- **Native local port forwarding (no external tunnel)**: Exposes the Live voice console (`8780`, `http`), the original Chinese 16 kHz voice Web UI (`8443`, `http`), and the OpenAI-compatible Realtime API (`8000`, `openai`). Opening the forwarded `http://127.0.0.1:<port>` page grants browser microphone access natively.
- **chief backend brain over your own bridge**: Delegations are posted to `<bridge-url>/api/delegate`; the returned short Chinese answer is sent back through `session.commentary.append` and spoken naturally by Sophon.
- **L4 24 GB VRAM tuned**: Keeps the 4B-Flash backend at `stage_id: 0 = 0.55` and `stage_id: 1 = 0.23` (about 18.3 GB of a 22.5 GiB L4), then protects the additional ASR process with the CPU fallback described above.
- **Optional Live mode**: Set `enable_live = 0` to run only the original voice page; the Live endpoint then shows a small disabled-mode information page instead of failing.
- **Idle auto-stop friendly**: Keeps the VM heartbeat alive during installation/model loading, then stops touching it once ready so Colab Playground's idle-stop watchdog can work normally.

## Install in Colab Playground

1. Open **Plugins** → **Install a plugin**.
2. Paste this repository URL:
   ```text
   https://github.com/wangdada8208/colab-plugin-sophon-realtime
   ```
3. Click **Check**, then **Install**.
4. Open **Sophon-Realtime Voice Chat** and click **Deploy**. Defaults are L4 GPU, Live port `8780`, voice web port `8443`, and API port `8000`.
5. Once **Ready**, forward the **Sophon × chief Live voice console** endpoint (`8780`) and open `http://127.0.0.1:8780`.

## chief bridge setup

The plugin never ships or hard-codes a private bridge address or token. Configure your own bridge in any of these ways:

- fill **chief bridge URL** in the deploy form (optional);
- open the console **设置** panel and fill the bridge URL and access token;
- use a bookmark in this form (URL-encode the values):
  ```text
  http://127.0.0.1:8780/#bridge=<urlencoded-bridge-url>&token=<urlencoded-token>
  ```

The browser stores both values only in its own `localStorage`. Because the token is carried in the URL **hash** rather than the query string, it is not sent in the page path or written to ordinary HTTP access logs. The page clears it from the address bar immediately after saving it.

Expected bridge contract:

- `GET /health` is public and returns a small health object;
- `GET /api/ping` requires `Authorization: Bearer <token>`;
- `GET /api/snapshot` requires the same Bearer token and returns lightweight machine status for the console status bar;
- `POST /api/delegate` requires the same Bearer token and accepts `{ "task": "...", "transcript": [...], "session_id": "..." }`;
- the POST response is `{ "ok": true, "reply": "...", "latency_ms": 123, "mode": "...", "tier": "tier0-fast" }` (the tier may also be `tier1-llm` or `tier2-handoff`).

For browser access from the forwarded localhost page, the bridge must also answer CORS preflights and include `Access-Control-Allow-Private-Network: true`.

## Ports

| Endpoint | Default VM Port | Path | Health Check |
| --- | --- | --- | --- |
| Sophon × chief Live voice console | `8780` | `/` | `/` |
| Voice Web UI | `8443` | `/` | `/` |
| Realtime API | `8000` | `/v1` | `/health` |

## What runs on the Colab VM

- Installs `zstd` via `apt-get` if missing.
- Restores `/content/sophon-realtime`, `/content/sophon-python`, and `/content/sophon-weights/Sophon-Realtime-4B-Flash` from Google Drive cache, or clones `adventists-ai/sophon-realtime@v1.6.3` and downloads `adventists-ai/Sophon-Realtime-4B-Flash` from Hugging Face on first run.
- Starts the vLLM-Omni Realtime backend on `127.0.0.1:<api_port>` and the original `sophon_web.py` UI on `127.0.0.1:<web_port>`.
- When Live mode is enabled, verifies or installs the gateway's Python dependencies (`numpy`, `websockets`, `aiohttp`, `scipy`, `transformers`; `torch` must already be present from the vLLM install), writes the chief console, patches the upstream gateway idempotently for CPU ASR fallback and unbound commentary speech, pre-downloads the ASR model, then starts `BUILD=flash PORT=<api_port> LIVE_PORT=<live_port> bash start_live.sh`.
- Stops the Live gateway, web UI, and backend when the run stops.

## Notes on missed 4B delegations

Upstream issue [`adventists-ai/sophon-realtime#20`](https://github.com/adventists-ai/sophon-realtime/issues/20) notes that native automatic delegation on the released 4B builds can be unstable. v0.3.0 therefore does not rely on native tool calling alone: the browser-side transcript fallback detects common chief queries and actions, applies an 8-second per-sentence cooldown, and can be switched off in **设置** with `智能自动委派`.

## Security notes

- No token, Tailscale IP, email, or private machine path belongs in this public repository.
- The access token is entered only in the browser and stored only in that browser's `localStorage`.
- Run your bridge on a Tailscale-only address or localhost, never on a wildcard public interface.
