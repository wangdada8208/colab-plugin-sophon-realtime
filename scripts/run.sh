#!/usr/bin/env bash
# Colab Playground plugin worker for Sophon-Realtime-4B-Flash (L4 / 24GB).
set -euo pipefail

RUN_DIR="${PLUGIN_RUN_DIR:-/tmp/sophon-plugin-run}"
STATUS_FILE="${PLUGIN_STATUS_FILE:-$RUN_DIR/status.json}"
HEARTBEAT_FILE="${PLUGIN_HEARTBEAT:-$RUN_DIR/heartbeat}"
DRIVE_DIR="${PLUGIN_DRIVE_DIR:-}"
if [ -z "$DRIVE_DIR" ] && [ -d "/content/drive/MyDrive" ]; then
  DRIVE_DIR="/content/drive/MyDrive"
fi
if [ -n "${PLUGIN_HF_TOKEN:-}" ]; then
  export HF_TOKEN="$PLUGIN_HF_TOKEN"
fi

CACHE_SUBDIR="${PLUGIN_INPUT_CACHE_DIR:-Sophon-Realtime-Cache}"
CACHE_SUBDIR="${CACHE_SUBDIR#/}"
CACHE_SUBDIR="${CACHE_SUBDIR%/}"
[ -z "$CACHE_SUBDIR" ] && CACHE_SUBDIR="Sophon-Realtime-Cache"

LANGUAGE="${PLUGIN_INPUT_LANGUAGE:-zh}"
WEB_PORT="${PLUGIN_INPUT_WEB_PORT:-8443}"
API_PORT="${PLUGIN_INPUT_API_PORT:-8000}"
ENABLE_LIVE="${PLUGIN_INPUT_ENABLE_LIVE:-1}"
LIVE_PORT="${PLUGIN_INPUT_LIVE_PORT:-8780}"
CHIEF_BRIDGE_URL="${PLUGIN_INPUT_CHIEF_BRIDGE_URL:-}"

MODEL_REPO="adventists-ai/Sophon-Realtime-4B-Flash"
REPO_DIR="/content/sophon-realtime"
FLASH_DIR="$REPO_DIR/flash"
PYTHON_BASE_DIR="/content/sophon-python"
WEIGHTS_ROOT="/content/sophon-weights"
WEIGHTS_DIR="$WEIGHTS_ROOT/Sophon-Realtime-4B-Flash"

mkdir -p "$RUN_DIR"

HB_PID=""
WEB_PID=""
LIVE_STUB_PID=""
LIVE_ACTIVE=0
CURRENT_STAGE="check"
CACHE_MODE="unknown"
GPU_NAME="unknown"
GPU_MEM_MIB="0"
SERVED_MODEL="$MODEL_REPO"
STOPPING=0

write_status() {
  local state="$1"
  local stage="$2"
  local progress="$3"
  local message="$4"
  local outputs_json="${5:-{}}"
  CURRENT_STAGE="$stage"
  python3 - "$STATUS_FILE" "$state" "$stage" "$progress" "$message" "$outputs_json" <<'PY'
import json, os, sys
path, state, stage, progress_s, message, outputs_s = sys.argv[1:7]
data = {"state": state, "stage": stage, "message": message}
if progress_s != "":
    try:
        data["progress"] = max(0.0, min(1.0, float(progress_s)))
    except ValueError:
        pass
if outputs_s and outputs_s != "{}":
    try:
        obj = json.loads(outputs_s)
        if isinstance(obj, dict) and obj:
            data["outputs"] = obj
    except Exception:
        pass
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False)
os.replace(tmp, path)
PY
}

fail() {
  local msg="$1"
  echo "[ERROR] $msg"
  stop_heartbeat_loop
  write_status "failed" "$CURRENT_STAGE" "" "$msg"
  exit 1
}

touch_heartbeat() {
  date -u +%s > "$HEARTBEAT_FILE" 2>/dev/null || touch "$HEARTBEAT_FILE" 2>/dev/null || true
}

start_heartbeat_loop() {
  touch_heartbeat
  (
    while true; do
      sleep 25
      touch_heartbeat
    done
  ) &
  HB_PID=$!
}

stop_heartbeat_loop() {
  if [ -n "${HB_PID:-}" ] && kill -0 "$HB_PID" 2>/dev/null; then
    kill "$HB_PID" 2>/dev/null || true
    wait "$HB_PID" 2>/dev/null || true
  fi
  HB_PID=""
}

cleanup() {
  if [ "$STOPPING" = "1" ]; then
    return
  fi
  STOPPING=1
  stop_heartbeat_loop
  if [ -n "${WEB_PID:-}" ] && kill -0 "$WEB_PID" 2>/dev/null; then
    kill "$WEB_PID" 2>/dev/null || true
  fi
  if [ -n "${LIVE_STUB_PID:-}" ] && kill -0 "$LIVE_STUB_PID" 2>/dev/null; then
    kill "$LIVE_STUB_PID" 2>/dev/null || true
  fi
  if [ -f "$REPO_DIR/live/stop_live.sh" ]; then
    (cd "$REPO_DIR/live" && LIVE_PORT="$LIVE_PORT" bash stop_live.sh >/dev/null 2>&1) || true
  fi
  if [ -f "$FLASH_DIR/stop.sh" ]; then
    (cd "$FLASH_DIR" && PORT="$API_PORT" bash stop.sh >/dev/null 2>&1) || true
  fi
}

on_signal() {
  echo "[SIGNAL] Shutting down Sophon services..."
  cleanup
  exit 0
}

trap on_signal SIGTERM SIGINT
trap cleanup EXIT

start_heartbeat_loop

# ---------- Stage 1: Check GPU, ports, tools, and Google Drive cache ----------
write_status "running" "check" "0.1" "Checking ports and GPU..."
if [ "$WEB_PORT" = "8080" ] || [ "$API_PORT" = "8080" ] || [ "$LIVE_PORT" = "8080" ]; then
  fail "Port 8080 is reserved by Colab. Please use 8443, 8000 and 8780."
fi
if [ "$WEB_PORT" = "$API_PORT" ] || [ "$WEB_PORT" = "$LIVE_PORT" ] || [ "$API_PORT" = "$LIVE_PORT" ]; then
  fail "web_port ($WEB_PORT), api_port ($API_PORT) and live_port ($LIVE_PORT) must all be different."
fi

if ! command -v nvidia-smi >/dev/null 2>&1; then
  fail "No NVIDIA GPU detected. Please choose an L4 (24GB+) runtime."
fi

GPU_LINE=$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits | head -n 1 || true)
[ -z "$GPU_LINE" ] && fail "Unable to query GPU via nvidia-smi."
GPU_NAME=$(echo "$GPU_LINE" | awk -F',' '{gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1}')
GPU_MEM_MIB=$(echo "$GPU_LINE" | awk -F',' '{gsub(/[^0-9]/, "", $2); print $2}')
echo "[check] GPU: $GPU_NAME (${GPU_MEM_MIB} MiB)"

if [ "${GPU_MEM_MIB:-0}" -lt 21000 ]; then
  fail "GPU $GPU_NAME (${GPU_MEM_MIB} MiB) does not have enough VRAM. Sophon-Realtime-4B-Flash requires L4/24GB+."
fi

write_status "running" "check" "0.5" "GPU ready: $GPU_NAME (${GPU_MEM_MIB} MiB)"

if ! command -v zstd >/dev/null 2>&1; then
  echo "[check] Installing zstd..."
  apt-get update -qq >"$RUN_DIR/apt.log" 2>&1 || true
  apt-get install -y -qq zstd >>"$RUN_DIR/apt.log" 2>&1 || fail "Failed to install zstd (see apt.log)."
fi

CACHE_DIR=""
ENV_ARCHIVE=""
WEIGHTS_ARCHIVE=""
MANIFEST=""
if [ -n "$DRIVE_DIR" ] && [ -d "$DRIVE_DIR" ]; then
  CACHE_DIR="$DRIVE_DIR/$CACHE_SUBDIR"
  ENV_ARCHIVE="$CACHE_DIR/sophon-4b-env.tar.zst"
  WEIGHTS_ARCHIVE="$CACHE_DIR/sophon-4b-weights.tar"
  MANIFEST="$CACHE_DIR/manifest.json"
  echo "[check] Google Drive connected: $CACHE_DIR"
else
  echo "[check] Google Drive not connected; will use local VM disk."
fi

write_status "running" "check" "1.0" "GPU $GPU_NAME verified"

# ---------- Stage 2: Restore from Drive cache (or first-time install) ----------
env_ready() {
  [ -x "$FLASH_DIR/.venv/bin/python" ] && \
  [ -f "$FLASH_DIR/config/sophon_realtime_flash_4b.yaml" ] && \
  [ -f "$REPO_DIR/community/dgx-spark/web/sophon_web.py" ]
}

weights_ready() {
  [ -f "$WEIGHTS_DIR/config.json" ] && \
  [ -f "$WEIGHTS_DIR/thinker/config.json" ] && \
  [ -d "$WEIGHTS_DIR/talker" ] && \
  [ -d "$WEIGHTS_DIR/voices" ]
}

if env_ready && weights_ready; then
  CACHE_MODE="local-reuse"
  echo "[restore] Local environment and weights already present; skipping extract."
  write_status "running" "restore" "1.0" "Reusing existing VM environment and weights"
elif [ -n "$ENV_ARCHIVE" ] && [ -s "$ENV_ARCHIVE" ] && [ -s "$WEIGHTS_ARCHIVE" ]; then
  CACHE_MODE="google-drive-cache"
  echo "[restore] Restoring environment & weights from Google Drive cache ($CACHE_DIR)..."
  write_status "running" "restore" "0.15" "Extracting Sophon environment from Google Drive (~25s)..."
  rm -rf "$REPO_DIR" "$PYTHON_BASE_DIR" "$WEIGHTS_ROOT"
  t0=$(date +%s)
  tar -I 'zstd -T0 -d -c' -xf "$ENV_ARCHIVE" -C /content >"$RUN_DIR/restore-env.log" 2>&1 \
    || fail "Failed to extract sophon-4b-env.tar.zst from Google Drive."
  t1=$(date +%s)
  echo "[restore] Environment extracted in $((t1 - t0))s"

  write_status "running" "restore" "0.55" "Extracting 4B model weights from Google Drive (~50s)..."
  tar -xf "$WEIGHTS_ARCHIVE" -C /content >"$RUN_DIR/restore-weights.log" 2>&1 \
    || fail "Failed to extract sophon-4b-weights.tar from Google Drive."
  t2=$(date +%s)
  echo "[restore] Weights extracted in $((t2 - t1))s (total $((t2 - t0))s)"

  env_ready || fail "Restored environment is incomplete."
  weights_ready || fail "Restored weights are incomplete."
  write_status "running" "restore" "1.0" "Restored from Google Drive cache in $((t2 - t0))s"
else
  CACHE_MODE="fresh-download"
  if [ -n "$CACHE_DIR" ]; then
    write_status "running" "restore" "0.05" "Drive cache not found yet; cloning & installing (first time ~15 min)..."
  else
    write_status "running" "restore" "0.05" "Google Drive not enabled; installing & downloading from scratch (~15 min)..."
  fi
  echo "[restore] Cache not available; cloning $MODEL_REPO setup..."
  rm -rf "$REPO_DIR" "$PYTHON_BASE_DIR" "$WEIGHTS_ROOT"
  git clone --depth 1 --branch v1.6.3 https://github.com/adventists-ai/sophon-realtime "$REPO_DIR" >"$RUN_DIR/git.log" 2>&1 \
    || fail "Failed to clone adventists-ai/sophon-realtime."

  python3 - "$FLASH_DIR/install.sh" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
repls = {
    "uv pip install $IDX vllm==0.30.0 ${TORCH_BACKEND:+--torch-backend=$TORCH_BACKEND}":
        "uv pip install --python .venv/bin/python $IDX vllm==0.30.0 ${TORCH_BACKEND:+--torch-backend=$TORCH_BACKEND}",
    "uv pip install $IDX vllm-omni==0.30.0 duplexjev-vllm==0.4.0":
        "uv pip install --python .venv/bin/python $IDX vllm-omni==0.30.0 duplexjev-vllm==0.4.0",
    "uv pip install $IDX -e ./plugin":
        "uv pip install --python .venv/bin/python $IDX -e ./plugin",
}
for old, new in repls.items():
    if old in s:
        s = s.replace(old, new, 1)
p.write_text(s, encoding="utf-8")
PY

  write_status "running" "restore" "0.20" "Installing Python & vLLM-Omni dependencies..."
  mkdir -p "$PYTHON_BASE_DIR" "$WEIGHTS_DIR"
  (
    cd "$FLASH_DIR"
    export UV_PYTHON_INSTALL_DIR="$PYTHON_BASE_DIR"
    bash install.sh >"$RUN_DIR/install.log" 2>&1 || bash install.sh >>"$RUN_DIR/install.log" 2>&1
  ) || fail "Sophon install.sh failed (see install.log)."

  "$FLASH_DIR/.venv/bin/python" -m pip install -q 'huggingface_hub[cli,hf_transfer]' aiohttp >"$RUN_DIR/pip-extra.log" 2>&1 \
    || fail "Failed to install huggingface_hub/aiohttp."

  write_status "running" "restore" "0.55" "Downloading Sophon-Realtime-4B-Flash weights (~12 GB)..."
  if ! env HF_HUB_ENABLE_HF_TRANSFER=1 "$FLASH_DIR/.venv/bin/hf" download "$MODEL_REPO" --local-dir "$WEIGHTS_DIR" >"$RUN_DIR/download.log" 2>&1; then
    "$FLASH_DIR/.venv/bin/hf" download "$MODEL_REPO" --local-dir "$WEIGHTS_DIR" >>"$RUN_DIR/download.log" 2>&1 \
      || fail "Failed to download $MODEL_REPO weights (see download.log)."
  fi
  weights_ready || fail "Downloaded weights are incomplete."

  if [ -n "$CACHE_DIR" ]; then
    write_status "running" "restore" "0.85" "Saving fast cache back to Google Drive..."
    mkdir -p "$CACHE_DIR"
    rm -f "$ENV_ARCHIVE.tmp" "$WEIGHTS_ARCHIVE.tmp"
    tar -C /content --exclude='sophon-realtime/flash/model' --exclude='sophon-realtime/flash/logs' --exclude='sophon-realtime/flash/.mps' \
      -cf - sophon-realtime sophon-python | zstd -T0 --fast=1 -q > "$ENV_ARCHIVE.tmp" && mv "$ENV_ARCHIVE.tmp" "$ENV_ARCHIVE" || true
    tar -C /content -cf "$WEIGHTS_ARCHIVE.tmp" sophon-weights && mv "$WEIGHTS_ARCHIVE.tmp" "$WEIGHTS_ARCHIVE" || true
  fi

  write_status "running" "restore" "1.0" "Environment and weights ready"
fi

# ---------- Patch L4 VRAM config & 16kHz duplex frontend (idempotent) ----------
python3 - "$FLASH_DIR/config/sophon_realtime_flash_4b.yaml" "$REPO_DIR/community/dgx-spark/web/sophon_frontend.html" "$LANGUAGE" <<'PY'
import re, sys
from pathlib import Path

cfg_path, html_path, lang = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]

# 1) Ensure stage_id 1 uses 0.23 GPU memory on 24GB L4 (total ~18.3/22.5 GB)
s = cfg_path.read_text(encoding="utf-8")
s2 = re.sub(r"(stage_id: 1\n  max_num_seqs: 8\n  gpu_memory_utilization: )0\.2(\n)", r"\g<1>0.23\g<2>", s, count=1)
if s2 != s:
    cfg_path.write_text(s2, encoding="utf-8")

# 2) Ensure frontend uses 16kHz pcm_f32le + chelsie + requested language
h = html_path.read_text(encoding="utf-8")
h = h.replace("Sophon-Realtime-32B-Tag · 全双工对话", "Sophon-Realtime · 全双工对话")
h = h.replace('        <option value="vivian_zh">vivian_zh（女·中）</option>\n', "")
if 'selected>chelsie' not in h:
    h = h.replace('<option value="chelsie">chelsie（默认）</option>', '<option value="chelsie" selected>chelsie（默认）</option>', 1)
h = h.replace(
    "const REC_RATE=24000;                 // 输入固定 24kHz（vLLM-Omni realtime 标准）",
    "const REC_RATE=16000;                 // Sophon duplex 输入固定 16kHz pcm_f32le",
)
h = h.replace(
    "// ScriptProcessor 的缓冲区按设备采样率运行，需重采样到 24k",
    "// ScriptProcessor 的缓冲区按设备采样率运行，需重采样到 16k",
)
if "Float32Array" not in h:
    m = re.search(r"  function pcm16ToBase64\(floatArr\)\{.*?\n  \}\n  function resample", h, re.S)
    if m:
        repl = """  function pcm16ToBase64(floatArr){
    // Sophon duplex 需要小端 float32；函数名沿用原文件，实际编码 Float32Array。
    const bytes=new Uint8Array(floatArr.buffer,floatArr.byteOffset,floatArr.byteLength);
    let str=''; const CH=0x8000;
    for(let i=0;i<bytes.length;i+=CH) str+=String.fromCharCode.apply(null,bytes.subarray(i,i+CH));
    return btoa(str);
  }
  function resample"""
        h = h[:m.start()] + repl + h[m.end():]
if "input_audio_format:'pcm_f32le'" not in h:
    pat = re.compile(r"    const session=\{.*?\n    \};\n    send\(\{type:'session\.update',session\}\);", re.S)
    m = pat.search(h)
    if m:
        repl = f"""    const session={{
      modalities:['audio','text'],
      input_audio_format:'pcm_f32le',
      output_audio_format:'pcm16',
      turn_detection:{{type:'server_vad'}},
      voice:$('#voice').value,
      extra_body:{{auto_response:true,language:'{lang}'}}
    }};
    send({{type:'session.update',session}});"""
        h = h[:m.start()] + repl + h[m.end():]
else:
    h = re.sub(r"language:'(zh|en)'", f"language:'{lang}'", h)

h = h.replace(
    "send({type:'input_audio_buffer.append',audio:pcm16ToBase64(pcm)});",
    "send({type:'input_audio_buffer.append',audio:pcm16ToBase64(pcm),format:'pcm_f32le',sample_rate_hz:REC_RATE});",
)
html_path.write_text(h, encoding="utf-8")
PY

"$FLASH_DIR/.venv/bin/python" -c 'import vllm, vllm_omni, sophon_realtime' >/dev/null 2>&1 \
  || fail "Python environment verification failed (vllm/vllm_omni/sophon_realtime import error)."
"$FLASH_DIR/.venv/bin/python" -c 'import aiohttp' >/dev/null 2>&1 \
  || "$FLASH_DIR/.venv/bin/python" -m pip install -q aiohttp >"$RUN_DIR/aiohttp.log" 2>&1 \
  || fail "Failed to install aiohttp for web frontend."

# ---------- Stage 3: Start Sophon Realtime vLLM-Omni backend ----------
write_status "running" "backend" "0.05" "Starting Sophon-Realtime-4B-Flash on port $API_PORT (compiles kernels ~6-12 min)..."
echo "[backend] Launching Sophon backend on port $API_PORT..."

backend_t0=$(date +%s)
(
  cd "$FLASH_DIR"
  unset CONFIG
  env GPU=0 PORT="$API_PORT" MODEL_DIR="$WEIGHTS_DIR" bash start.sh >"$RUN_DIR/start.log" 2>&1
) &
START_PID=$!

while kill -0 "$START_PID" 2>/dev/null; do
  elapsed=$(( $(date +%s) - backend_t0 ))
  # Estimate progress smoothly up to 0.92 over ~720s
  prog=$(awk -v e="$elapsed" 'BEGIN{p=0.08+(e/760.0)*0.84; if(p>0.92) p=0.92; printf "%.2f", p}')
  mins=$(( elapsed / 60 ))
  secs=$(( elapsed % 60 ))
  if curl -sf -m 2 "http://127.0.0.1:$API_PORT/health" >/dev/null 2>&1; then
    write_status "running" "backend" "0.94" "Model loaded, running realtime warm-up (${mins}m ${secs}s)..."
  else
    write_status "running" "backend" "$prog" "Loading 4B model & compiling CUDA kernels (${mins}m ${secs}s)..."
  fi
  sleep 10
done

if ! wait "$START_PID"; then
  tail -n 30 "$RUN_DIR/start.log" 2>/dev/null || true
  tail -n 40 "$FLASH_DIR/logs/server_${API_PORT}.log" 2>/dev/null || true
  fail "Sophon backend failed to start (see logs/server_${API_PORT}.log)."
fi

curl -sf -m 5 "http://127.0.0.1:$API_PORT/health" >/dev/null \
  || fail "Sophon backend health check failed on port $API_PORT."

SERVED_MODEL=$(curl -sf -m 5 "http://127.0.0.1:$API_PORT/v1/models" | python3 -c 'import json,sys; d=json.load(sys.stdin).get("data") or []; print(d[0]["id"] if d else "Sophon-Realtime-4B-Flash")' 2>/dev/null || echo "$MODEL_REPO")
backend_elapsed=$(( $(date +%s) - backend_t0 ))
echo "[backend] Ready in ${backend_elapsed}s; model=$SERVED_MODEL"
write_status "running" "backend" "1.0" "Sophon backend ready (${backend_elapsed}s)"

# ---------- Stage 4: Start Chinese 16kHz Full-Duplex Voice Web UI ----------
write_status "running" "web" "0.3" "Starting Voice Web UI on port $WEB_PORT..."
"$FLASH_DIR/.venv/bin/python" "$REPO_DIR/community/dgx-spark/web/sophon_web.py" \
  --host 127.0.0.1 --port "$WEB_PORT" --backend "ws://127.0.0.1:$API_PORT" \
  >"$RUN_DIR/web.log" 2>&1 < /dev/null &
WEB_PID=$!

web_ok=0
for _ in $(seq 1 30); do
  if curl -fsS -m 2 "http://127.0.0.1:$WEB_PORT/" 2>/dev/null | grep -q 'Sophon'; then
    web_ok=1
    break
  fi
  kill -0 "$WEB_PID" 2>/dev/null || break
  sleep 1
done

if [ "$web_ok" != "1" ]; then
  tail -n 30 "$RUN_DIR/web.log" 2>/dev/null || true
  fail "Voice Web UI failed to start on port $WEB_PORT."
fi

echo "[web] Voice Web UI listening on http://127.0.0.1:$WEB_PORT (backend ws://127.0.0.1:$API_PORT)"

# ---------- Stage 5: Start GPT-Live gateway with chief delegation ----------
if [ "$ENABLE_LIVE" != "0" ]; then
  write_status "running" "live" "0.05" "Preparing Live gateway dependencies..."
  echo "[live] Preparing sophon_live dependencies..."
  [ -f "$REPO_DIR/live/start_live.sh" ] || fail "live/start_live.sh is missing in the restored Sophon repository."
  [ -f "$REPO_DIR/live/sophon_live/static/index.html" ] || fail "live/sophon_live/static/index.html is missing in the restored Sophon repository."

  "$FLASH_DIR/.venv/bin/python" -c 'import torch' >/dev/null 2>&1     || fail "torch is missing from the Sophon Python environment; the base vLLM install is incomplete."

  live_missing=""
  for mod in numpy websockets aiohttp scipy transformers; do
    if ! "$FLASH_DIR/.venv/bin/python" -c "import $mod" >/dev/null 2>&1; then
      live_missing="$live_missing $mod"
    fi
  done
  if [ -n "$live_missing" ]; then
    echo "[live] Installing missing Python dependencies:$live_missing"
    "$FLASH_DIR/.venv/bin/python" -m pip install -q numpy websockets aiohttp scipy transformers >"$RUN_DIR/live-pip.log" 2>&1       || fail "Failed to install sophon_live Python dependencies (see live-pip.log)."
  fi
  if ! "$FLASH_DIR/.venv/bin/python" -c 'from transformers import AutoProcessor, AutoModelForMultimodalLM' >/dev/null 2>&1; then
    echo "[live] Installing/upgrading transformers for Qwen3-ASR support..."
    "$FLASH_DIR/.venv/bin/python" -m pip install -q -U transformers >"$RUN_DIR/live-pip-transformers.log" 2>&1       || fail "Failed to install a transformers version with multimodal model support (see live-pip-transformers.log)."
  fi
  "$FLASH_DIR/.venv/bin/python" -c 'import numpy, websockets, aiohttp, scipy, torch; from transformers import AutoProcessor, AutoModelForMultimodalLM' >/dev/null 2>&1     || fail "sophon_live dependency verification failed."

  write_status "running" "live" "0.18" "Patching Live voice console for chief bridge..."
  "$FLASH_DIR/.venv/bin/python" - "$REPO_DIR/live/sophon_live/static/index.html" "$CHIEF_BRIDGE_URL" <<'PY'
import json
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
default_url = (sys.argv[2] if len(sys.argv) > 2 else "").strip()
h = path.read_text(encoding="utf-8")


def js_string(s: str) -> str:
    return json.dumps(s, ensure_ascii=False).replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")


if "SOPHON_CHIEF_PATCH_V1" in h:
    h = re.sub(
        r"const CHIEF_DEFAULT_URL = .*?;\n",
        "const CHIEF_DEFAULT_URL = " + js_string(default_url) + ";\n",
        h,
        count=1,
    )
    path.write_text(h, encoding="utf-8")
    print("already patched; refreshed chief default URL")
    raise SystemExit(0)

persona = "你是 chief，主人的本机与全盘进度幕僚。说话简短、利落、自然，像得力助手一样。日常闲聊直接一两句回复。只要主人要求查机器状态、磁盘、服务、项目或 Bot 进度、GitHub、Linear、Slack，或要求执行本机或后台任务，你先用一句很短的口语回应，例如“好嘞，我查一下”，然后立刻调用 delegate 委派给后端，不要自己编造结果。委派结果返回后，用自然口语转述，不要逐字念长路径或网址。"
h2, n = re.subn(
    r'<textarea id="ins" rows="6">.*?</textarea>',
    '<textarea id="ins" rows="6">' + persona + '</textarea>',
    h,
    count=1,
    flags=re.S,
)
if n != 1:
    raise SystemExit("persona textarea not found")
h = h2

old_be = '<select id="be"><option value="auto" selected>内置演示后端</option><option value="manual">手动回答</option></select>'
new_be = '<select id="be"><option value="chief" selected>chief 后台大脑</option><option value="auto">内置演示后端</option><option value="manual">手动回答</option></select>'
if old_be not in h:
    raise SystemExit("backend select not found")
h = h.replace(old_be, new_be, 1)

old_hint = "问时间、日期、天气、关灯这类事会触发委派：内置演示后端查真实时间和天气（Open-Meteo），设备类操作模拟成功；其他问题可切到“手动回答”自己当后端。"
new_hint = "查机器状态、磁盘、项目或 Bot 进度、GitHub、Linear、Slack，以及下达后台执行任务时，会委派给 chief；请先在上方填好桥接地址和访问令牌。也可切回内置演示后端或手动回答。"
if old_hint in h:
    h = h.replace(old_hint, new_hint, 1)

bridge_html = '''    <div id="chiefcfg" style="border:1px solid var(--line);border-radius:8px;padding:8px;background:#0d1117">
      <label>chief 桥接设置</label>
      <div style="margin-bottom:6px"><input id="chiefurl" type="text" placeholder="桥接地址，例如 http://网内地址:8785" autocomplete="off"></div>
      <div style="margin-bottom:6px"><input id="chieftoken" type="password" placeholder="访问令牌（只保存在此浏览器）" autocomplete="off"></div>
      <div class="row"><button id="chieftest" type="button">测试连接</button><span id="chiefstatus" class="hint">未测试</span></div>
    </div>
'''
anchor = '    <div class="row">\n      <div><label>注入方式</label>'
if anchor not in h:
    raise SystemExit("settings insertion anchor not found")
h = h.replace(anchor, bridge_html + anchor, 1)

js_anchor = 'const $ = s => document.querySelector(s);\n'
if js_anchor not in h:
    raise SystemExit("script anchor not found")
chief_js = '''/* SOPHON_CHIEF_PATCH_V1 */
const CHIEF_DEFAULT_URL = __DEFAULT_URL_JSON__;
let transcriptLog = [];
window.sophonSessionId = "";
function lsGet(k) { try { return localStorage.getItem(k) || ""; } catch (e) { return ""; } }
function lsSet(k, v) { try { localStorage.setItem(k, v); } catch (e) {} }
function chiefEndpoint() { const el = $("#chiefurl"); return ((el && el.value) || "").trim().replace(/\\/+$/, ""); }
function chiefToken() { const el = $("#chieftoken"); return ((el && el.value) || "").trim(); }
function noteTranscript(role, delta) {
  if (!delta) return;
  const last = transcriptLog[transcriptLog.length - 1];
  if (last && last.role === role) last.text += delta;
  else transcriptLog.push({role, text: delta});
  if (transcriptLog.length > 12) transcriptLog.splice(0, transcriptLog.length - 12);
}
function recentTranscript() { return transcriptLog.slice(-10).map(x => ({role: x.role, text: x.text})); }
function setChiefStatus(text, color) { const el = $("#chiefstatus"); if (!el) return; el.textContent = text; el.style.color = color || ""; }
async function testChiefConnection() {
  const url = chiefEndpoint(), token = chiefToken();
  if (!url) { setChiefStatus("请先填桥接地址", "var(--warn)"); return; }
  if (!token) { setChiefStatus("请先填访问令牌", "var(--warn)"); return; }
  setChiefStatus("测试中…", "var(--sub)");
  const ctrl = new AbortController(); const timer = setTimeout(() => ctrl.abort(), 8000);
  try {
    const resp = await fetch(url + "/api/ping", {headers: {Authorization: "Bearer " + token}, signal: ctrl.signal});
    if (resp.ok) setChiefStatus("连接正常", "var(--acc)");
    else setChiefStatus("鉴权或地址错误（HTTP " + resp.status + "）", "var(--bad)");
  } catch (e) {
    setChiefStatus("连接失败：" + (e && e.message ? e.message : e), "var(--bad)");
  } finally { clearTimeout(timer); }
}
(function initChiefBridgeControls() {
  const u = $("#chiefurl"), t = $("#chieftoken"), b = $("#chieftest");
  if (!u || !t || !b) return;
  u.value = lsGet("sophon.chiefBridgeUrl") || CHIEF_DEFAULT_URL || "";
  t.value = lsGet("sophon.chiefBridgeToken") || "";
  u.addEventListener("change", () => lsSet("sophon.chiefBridgeUrl", u.value.trim()));
  u.addEventListener("blur", () => lsSet("sophon.chiefBridgeUrl", u.value.trim()));
  t.addEventListener("change", () => lsSet("sophon.chiefBridgeToken", t.value.trim()));
  t.addEventListener("blur", () => lsSet("sophon.chiefBridgeToken", t.value.trim()));
  b.addEventListener("click", testChiefConnection);
})();
'''.replace("__DEFAULT_URL_JSON__", js_string(default_url))
h = h.replace(js_anchor, js_anchor + chief_js, 1)

old_started = 'if (t === "session.started") { running = true; setSt("对话中 · " + ev.session.id.slice(0, 14), "on"); playT = ctx.currentTime + 0.1; }'
new_started = 'if (t === "session.started") { running = true; window.sophonSessionId = ev.session.id || ""; setSt("对话中 · " + ev.session.id.slice(0, 14), "on"); playT = ctx.currentTime + 0.1; }'
if old_started not in h:
    raise SystemExit("session.started handler not found")
h = h.replace(old_started, new_started, 1)

old_user_delta = 'curUser.textContent += ev.delta; waitingReply = true;'
new_user_delta = 'curUser.textContent += ev.delta; noteTranscript("user", ev.delta); waitingReply = true;'
if old_user_delta not in h:
    raise SystemExit("input transcript handler not found")
h = h.replace(old_user_delta, new_user_delta, 1)

old_asst_delta = 'curAsst.textContent += ev.delta; curUser = null; $("#chat").scrollTop = 1e9;'
new_asst_delta = 'curAsst.textContent += ev.delta; noteTranscript("assistant", ev.delta); curUser = null; $("#chat").scrollTop = 1e9;'
if old_asst_delta not in h:
    raise SystemExit("output transcript handler not found")
h = h.replace(old_asst_delta, new_asst_delta, 1)

start = h.find("async function onDelegation(d) {")
end = h.find("function inject(id, text, via, setR) {", start)
if start < 0 or end < 0:
    raise SystemExit("onDelegation block not found")
new_ondelegation = '''async function onDelegation(d) {
  nDeleg++; $("#ndl").textContent = nDeleg; lastDelegId = d.id;
  const card = document.createElement("div"); card.className = "deleg";
  card.innerHTML = `<div>🔀 委派 <b></b></div><div class="t">delegation_id ${d.id}</div><div class="r">后端处理中…</div>`;
  card.querySelector("b").textContent = d.task || "（未带任务文本）"; $("#chat").appendChild(card); $("#chat").scrollTop = 1e9;
  const setR = t => card.querySelector(".r").textContent = t;
  if ($("#be").value === "manual") { pendingDeleg = {id: d.id, setR}; $("#manual").style.display = ""; $("#mtask").textContent = d.task || d.id; $("#mtext").focus(); setR("等你手动回答…"); return; }
  if ($("#be").value === "chief") {
    const url = chiefEndpoint(), token = chiefToken();
    const task = d.task || (curUser && curUser.textContent) || "";
    if (!url || !token) {
      const msg = "chief 桥接还没有配置好，请先在左侧填写桥接地址和访问令牌。";
      inject(d.id, msg, $("#via").value, setR);
      setR("chief 未配置：请填写桥接地址和访问令牌");
      return;
    }
    setR("chief 处理中…");
    const ctrl = new AbortController(); const timer = setTimeout(() => ctrl.abort(), 56000);
    try {
      const resp = await fetch(url + "/api/delegate", {
        method: "POST",
        headers: {"Content-Type": "application/json", Authorization: "Bearer " + token},
        body: JSON.stringify({task, transcript: recentTranscript(), session_id: window.sophonSessionId || ""}),
        signal: ctrl.signal,
      });
      const data = await resp.json().catch(() => ({}));
      if (!resp.ok || !data.ok || !data.reply) throw new Error((data && data.error) || ("HTTP " + resp.status));
      inject(d.id, String(data.reply), $("#via").value, setR);
    } catch (e) {
      const detail = "chief 调用失败：" + (e && e.message ? e.message : e);
      inject(d.id, "chief 后台暂时没有应答，请检查桥接连接后再试。", $("#via").value, setR);
      setR(detail);
    } finally { clearTimeout(timer); }
    return;
  }
  let r = null;
  try { r = await demoBackend(d.task || (curUser && curUser.textContent) || ""); } catch (e) { r = null; }
  if (r === null) { pendingDeleg = {id: d.id, setR}; $("#manual").style.display = ""; $("#mtask").textContent = d.task || d.id; setR("演示后端答不了这个，请手动回答（或 10 秒后自动兜底）");
    setTimeout(() => { if (pendingDeleg && pendingDeleg.id === d.id) inject(d.id, /[一-鿿]/.test(d.task || "") ? "这个后端暂时查不到，请委婉地告诉用户，换个问法试试。" : "The backend couldn't find this; tell the user politely and suggest rephrasing.", $("#via").value, setR); }, 10000); return; }
  setTimeout(() => inject(d.id, r, $("#via").value, setR), Math.max(0, +$("#bdelay").value) * 1000);
}
'''
h = h[:start] + new_ondelegation + h[end:]

path.write_text(h, encoding="utf-8")
print("patched chief live page")
PY

  write_status "running" "live" "0.28" "Starting Live gateway on port $LIVE_PORT (first run downloads the small ASR model)..."
  echo "[live] Starting sophon_live gateway on port $LIVE_PORT..."
  live_t0=$(date +%s)
  (
    cd "$REPO_DIR/live"
    env BUILD=flash PORT="$API_PORT" LIVE_PORT="$LIVE_PORT" SOPHON_LIVE_ALLOW_ORIGINS="http://127.0.0.1:$LIVE_PORT,http://localhost:$LIVE_PORT" bash start_live.sh
  ) >"$RUN_DIR/live-start.log" 2>&1 &
  LIVE_START_PID=$!

  while kill -0 "$LIVE_START_PID" 2>/dev/null; do
    elapsed=$(( $(date +%s) - live_t0 ))
    prog=$(awk -v e="$elapsed" 'BEGIN{p=0.30+(e/180.0)*0.58; if(p>0.88) p=0.88; printf "%.2f", p}')
    mins=$(( elapsed / 60 ))
    secs=$(( elapsed % 60 ))
    write_status "running" "live" "$prog" "Loading Live ASR and starting gateway (${mins}m ${secs}s)..."
    sleep 5
  done

  if ! wait "$LIVE_START_PID"; then
    cat "$RUN_DIR/live-start.log" 2>/dev/null || true
    tail -n 40 "$REPO_DIR/live/logs/live_${LIVE_PORT}.log" 2>/dev/null || true
    fail "Sophon Live gateway failed to start (see logs/live_${LIVE_PORT}.log)."
  fi
  cat "$RUN_DIR/live-start.log" 2>/dev/null || true

  live_ok=0
  for _ in $(seq 1 20); do
    if curl -fsS -m 2 "http://127.0.0.1:$LIVE_PORT/" 2>/dev/null | grep -q 'Sophon Live'; then
      live_ok=1
      break
    fi
    sleep 1
  done
  if [ "$live_ok" != "1" ]; then
    tail -n 40 "$REPO_DIR/live/logs/live_${LIVE_PORT}.log" 2>/dev/null || true
    fail "Live gateway did not serve the voice console on port $LIVE_PORT."
  fi
  LIVE_ACTIVE=1
  live_elapsed=$(( $(date +%s) - live_t0 ))
  echo "[live] Live gateway ready in ${live_elapsed}s on http://127.0.0.1:$LIVE_PORT"
else
  write_status "running" "live" "0.4" "Live mode disabled; starting a small information page on port $LIVE_PORT..."
  echo "[live] enable_live=0; starting disabled-mode information page on port $LIVE_PORT"
  LIVE_DISABLED_DIR="$RUN_DIR/live-disabled"
  mkdir -p "$LIVE_DISABLED_DIR"
  cat > "$LIVE_DISABLED_DIR/index.html" <<'HTML'
<!doctype html><html lang="zh"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Sophon Live 已停用</title><style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#0d1117;color:#e6edf3;font:16px/1.7 -apple-system,"PingFang SC","Microsoft YaHei",sans-serif}.card{max-width:620px;padding:28px;border:1px solid #30363d;border-radius:14px;background:#161b22}h1{font-size:22px;margin:0 0 12px}code{background:#0d1117;padding:2px 6px;border-radius:5px}</style></head><body><main class="card"><h1>Sophon Live 已停用</h1><p>本次部署选择了 <code>enable_live = 0</code>，所以没有启动对接后台大脑的 Live 网关。</p><p>请改用端口 8443 的普通全双工语音网页，或重新部署并开启 Live 模式。</p></main></body></html>
HTML
  python3 -m http.server "$LIVE_PORT" --bind 127.0.0.1 --directory "$LIVE_DISABLED_DIR" >"$RUN_DIR/live-disabled.log" 2>&1 </dev/null &
  LIVE_STUB_PID=$!
  stub_ok=0
  for _ in $(seq 1 15); do
    if curl -fsS -m 2 "http://127.0.0.1:$LIVE_PORT/" 2>/dev/null | grep -q 'Sophon Live'; then
      stub_ok=1
      break
    fi
    kill -0 "$LIVE_STUB_PID" 2>/dev/null || break
    sleep 1
  done
  [ "$stub_ok" = "1" ] || fail "Failed to start the disabled-mode Live information page on port $LIVE_PORT."
fi

# Stop startup heartbeat loop once ready so Colab Playground's idle-stop watchdog works
# accurately based on real GPU utilization (>=5% while chatting, 0% when idle).
stop_heartbeat_loop
touch_heartbeat

OUTPUTS_JSON=$(python3 - "$GPU_NAME" "$GPU_MEM_MIB" "$CACHE_MODE" "$SERVED_MODEL" "$LANGUAGE" "$WEB_PORT" "$API_PORT" "$LIVE_PORT" "$LIVE_ACTIVE" <<'PY'
import json, sys
gpu, mem, mode, model, lang, wport, aport, lport, live_active = sys.argv[1:10]
print(json.dumps({
    "gpu": f"{gpu} ({mem} MiB)",
    "cache_source": mode,
    "model": model,
    "language": lang,
    "web_port": int(wport),
    "api_port": int(aport),
    "live_enabled": live_active == "1",
    "live_port": int(lport),
}, ensure_ascii=False))
PY
)

if [ "$LIVE_ACTIVE" = "1" ]; then
  ready_message="Sophon-Realtime Live is ready! Forward port $LIVE_PORT and open http://127.0.0.1:$LIVE_PORT for the chief voice console."
else
  ready_message="Sophon-Realtime is ready (Live disabled). Forward port $WEB_PORT and open http://127.0.0.1:$WEB_PORT."
fi
write_status "ready" "live" "1.0" "$ready_message" "$OUTPUTS_JSON"
echo "[ready] Waiting for requests (idle-stop watchdog active via GPU utilization)."

# ---------- Foreground supervisor loop ----------
while true; do
  sleep 15
  if ! kill -0 "$WEB_PID" 2>/dev/null; then
    fail "Voice Web UI process exited unexpectedly."
  fi
  if [ "$LIVE_ACTIVE" = "1" ]; then
    if ! curl -sf -m 5 "http://127.0.0.1:$LIVE_PORT/health" >/dev/null 2>&1; then
      sleep 5
      if ! curl -sf -m 5 "http://127.0.0.1:$LIVE_PORT/health" >/dev/null 2>&1; then
        fail "Sophon Live gateway stopped responding on port $LIVE_PORT."
      fi
    fi
  elif [ -n "${LIVE_STUB_PID:-}" ] && ! kill -0 "$LIVE_STUB_PID" 2>/dev/null; then
    fail "Live disabled-mode information page exited unexpectedly."
  fi
  if ! curl -sf -m 5 "http://127.0.0.1:$API_PORT/health" >/dev/null 2>&1; then
    sleep 5
    if ! curl -sf -m 5 "http://127.0.0.1:$API_PORT/health" >/dev/null 2>&1; then
      fail "Sophon backend stopped responding on port $API_PORT."
    fi
  fi
done
