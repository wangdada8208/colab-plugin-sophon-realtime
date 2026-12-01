# Sophon-Realtime Colab Playground Plugin

A [Colab Playground](https://github.com/scarletkc/colab-playground) plugin that deploys [Sophon-Realtime-4B-Flash](https://github.com/adventists-ai/sophon-realtime) (`v1.6.3`) full-duplex voice chat on a Google Colab L4 GPU, with an optional GPT-Live gateway that can delegate backend questions to your own **chief bridge**.

## Features

- **Fast Google Drive cache restore**: When Google Drive is enabled for the run, automatically extracts `sophon-4b-env.tar.zst` and `sophon-4b-weights.tar` from `MyDrive/<cache_dir>` (default `Sophon-Realtime-Cache`) in about 76 seconds; if no cache exists yet, installs and downloads once and saves the cache back to Drive.
- **Native local port forwarding (no external tunnel)**: Exposes the Live voice console (`8780`, `http`), the original Chinese 16 kHz voice Web UI (`8443`, `http`), and the OpenAI-compatible Realtime API (`8000`, `openai`). Opening the forwarded `http://127.0.0.1:<port>` page grants browser microphone access natively.
- **chief backend brain over your own bridge**: The Live console adds a chief settings panel. After you enter your bridge URL and access token, delegations are posted to `<bridge-url>/api/delegate`; the returned short Chinese answer is sent back through `session.commentary.append` (or the selected injection mode) and spoken naturally by Sophon.
- **L4 24 GB VRAM tuned**: Keeps the 4B-Flash backend at `stage_id: 0 = 0.55` and `stage_id: 1 = 0.23` (about 18.3 GB of a 22.5 GiB L4). The Live gateway additionally loads `Qwen/Qwen3-ASR-0.6B-hf` for user transcripts (upstream documentation budget: about 2 GB), so the combined setup fits an L4 but leaves limited headroom.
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

The plugin never ships or hard-codes a private bridge address or token. Configure your own bridge in either place:

- fill **chief bridge URL** in the deploy form (optional), or
- open the Live console and fill the bridge URL and access token in the **chief 桥接设置** panel.

The browser stores both values only in its own `localStorage`. Use **测试连接** to call `GET <bridge-url>/api/ping`; green means the URL and Bearer token were accepted.

Expected bridge contract:

- `GET /health` is public and returns a small health object;
- `GET /api/ping` requires `Authorization: Bearer <token>`;
- `POST /api/delegate` requires the same Bearer token and accepts `{ "task": "...", "transcript": [...], "session_id": "..." }`;
- the POST response is `{ "ok": true, "reply": "...", "latency_ms": 123, "mode": "..." }`.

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
- When Live mode is enabled, verifies or installs the gateway's Python dependencies (`numpy`, `websockets`, `aiohttp`, `scipy`, `transformers`; `torch` must already be present from the vLLM install), patches the upstream Live console idempotently for chief delegation, then starts `BUILD=flash PORT=<api_port> LIVE_PORT=<live_port> bash start_live.sh`.
- Stops the Live gateway, web UI, and backend when the run stops.

## Upstream limitation to know

Live delegation is emitted only when the Sophon engine decides to call the `delegate` tool. Upstream issue [`adventists-ai/sophon-realtime#20`](https://github.com/adventists-ai/sophon-realtime/issues/20) says the released 4B builds do not currently support native tool calling reliably, while the Live feature itself is tested by upstream on the larger builds. The plugin wires the full path end to end, but if the 4B model never emits `session.delegation.created`, that is an upstream model limitation rather than a bridge configuration problem. The backend selector still keeps the built-in demo backend and manual answer modes as fallbacks.

## Security notes

- No token, Tailscale IP, email, or private machine path belongs in this public repository.
- The access token is entered only in the browser and stored only in that browser's `localStorage`.
- Run your bridge on a Tailscale-only address or localhost, never on a wildcard public interface.
