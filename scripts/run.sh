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
LIVE_LAUNCH_PID=""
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
  if [ -n "${LIVE_LAUNCH_PID:-}" ] && kill -0 "$LIVE_LAUNCH_PID" 2>/dev/null; then
    kill "$LIVE_LAUNCH_PID" 2>/dev/null || true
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

  write_status "running" "restore" "0.55" "Downloading Sophon-Realtime-4B-Flash weights (~12 GB, stable single-stream mode)..."
  cat > "$RUN_DIR/download_weights.py" <<'PYDOWN'
import sys
from huggingface_hub import snapshot_download
snapshot_download(
    repo_id=sys.argv[1],
    local_dir=sys.argv[2],
    max_workers=1,
)
print("weights snapshot download complete", flush=True)
PYDOWN
  "$FLASH_DIR/.venv/bin/python" "$RUN_DIR/download_weights.py" "$MODEL_REPO" "$WEIGHTS_DIR" >"$RUN_DIR/download.log" 2>&1 &
  DOWNLOAD_PID=$!
  download_t0=$(date +%s)
  while kill -0 "$DOWNLOAD_PID" 2>/dev/null; do
    mib=$(du -sm "$WEIGHTS_DIR" 2>/dev/null | awk '{print $1}')
    mib=${mib:-0}
    elapsed=$(( $(date +%s) - download_t0 ))
    prog=$(awk -v m="$mib" 'BEGIN{p=0.55+(m/12000.0)*0.28; if(p>0.83) p=0.83; printf "%.2f", p}')
    mem=$(free -m 2>/dev/null | awk '/^Mem:/ {print $3 "/" $2 "MiB"}')
    write_status "running" "restore" "$prog" "Downloading weights steadily: ${mib} MiB / ~12000 MiB, RAM ${mem:-unknown}, ${elapsed}s"
    sleep 10
  done
  if ! wait "$DOWNLOAD_PID"; then
    echo "[restore] stable download failed; retrying once with the standard CLI downloader..."
    HF_HUB_DOWNLOAD_TIMEOUT=30 "$FLASH_DIR/.venv/bin/hf" download "$MODEL_REPO" --local-dir "$WEIGHTS_DIR" --max-workers 1 >>"$RUN_DIR/download.log" 2>&1 \
      || fail "Failed to download $MODEL_REPO weights (see download.log)."
  fi
  weights_ready || fail "Downloaded weights are incomplete."
  echo "[restore] Weight download finished in $(( $(date +%s) - download_t0 ))s without hf_transfer"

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
if [ -L "$FLASH_DIR/model" ] || [ -e "$FLASH_DIR/model" ]; then
  rm -rf "$FLASH_DIR/model"
fi
ln -s "$WEIGHTS_DIR" "$FLASH_DIR/model"
echo "[backend] Linked flash/model -> $WEIGHTS_DIR (upstream start.sh serves that path)."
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

  write_status "running" "live" "0.16" "Installing chief voice console and gateway patches..."
  echo "[live] Writing chief voice console (SOPHON_CHIEF_CONSOLE_V3)..."
  cat > "$REPO_DIR/live/sophon_live/static/index.html" <<'SOPHON_CHIEF_CONSOLE_HTML'
<!doctype html>
<html lang="zh">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="icon" href="data:,">
<title>智子 × chief 语音幕僚控制台</title>
<style>
:root{
  --bg:#070b12;--bg2:#0c1320;--panel:rgba(15,23,38,.86);--panel2:rgba(20,31,50,.78);--line:rgba(126,155,190,.22);
  --fg:#eef6ff;--sub:#8ea2ba;--dim:#5f7088;--acc:#31e6b0;--acc2:#7c6cff;--blue:#4aa3ff;--warn:#ffc857;--bad:#ff6b7a;
  --me:#1f6feb;--shadow:0 24px 80px rgba(0,0,0,.42);--radius:22px;
}
*{box-sizing:border-box}html,body{height:100%}body{margin:0;color:var(--fg);font:14px/1.55 -apple-system,BlinkMacSystemFont,"PingFang SC","Microsoft YaHei","Segoe UI",sans-serif;background:
radial-gradient(circle at 18% -10%,rgba(49,230,176,.17),transparent 32%),radial-gradient(circle at 82% 4%,rgba(124,108,255,.18),transparent 34%),linear-gradient(145deg,var(--bg),var(--bg2) 62%,#08101c);overflow:hidden}
button,input,textarea,select{font:inherit}button{cursor:pointer}.hidden{display:none!important}
.topbar{height:72px;padding:12px 18px;display:flex;align-items:center;gap:14px;border-bottom:1px solid var(--line);background:rgba(6,10,18,.66);backdrop-filter:blur(18px)}
.brand{display:flex;align-items:center;gap:12px;min-width:260px}.logo{width:42px;height:42px;border-radius:14px;display:grid;place-items:center;font-weight:800;font-size:20px;color:#03261d;background:linear-gradient(135deg,var(--acc),#8affdf);box-shadow:0 0 30px rgba(49,230,176,.28)}
.brand h1{font-size:18px;margin:0;letter-spacing:.2px}.brand p{margin:1px 0 0;color:var(--sub);font-size:12px}.top-actions{margin-left:auto;display:flex;align-items:center;gap:9px;flex-wrap:wrap;justify-content:flex-end}
.pill{height:34px;display:inline-flex;align-items:center;gap:7px;border:1px solid var(--line);border-radius:999px;padding:0 12px;background:rgba(14,22,36,.72);color:var(--sub);white-space:nowrap}.pill.good{color:var(--acc);border-color:rgba(49,230,176,.45);background:rgba(49,230,176,.08)}.pill.bad{color:var(--bad);border-color:rgba(255,107,122,.42)}.pill.warn{color:var(--warn);border-color:rgba(255,200,87,.4)}
.dot{width:8px;height:8px;border-radius:50%;background:var(--dim);box-shadow:0 0 0 3px rgba(95,112,136,.12)}.good .dot{background:var(--acc);box-shadow:0 0 12px rgba(49,230,176,.8)}.bad .dot{background:var(--bad)}.warn .dot{background:var(--warn)}
.voice-wrap{display:inline-flex;align-items:center;gap:7px;color:var(--sub);font-size:12px}.voice-wrap select{height:34px;border-radius:999px;border:1px solid var(--line);background:#0c1422;color:var(--fg);padding:0 10px;outline:none}
.ghost-btn{height:34px;border:1px solid var(--line);border-radius:999px;background:rgba(14,22,36,.72);color:var(--fg);padding:0 12px}.ghost-btn:hover{border-color:rgba(142,162,186,.58);background:rgba(28,40,62,.8)}
.layout{height:calc(100vh - 72px);display:grid;grid-template-columns:minmax(380px,44%) 1fr;gap:16px;padding:16px;position:relative}.panel{border:1px solid var(--line);border-radius:var(--radius);background:var(--panel);box-shadow:var(--shadow);backdrop-filter:blur(18px);min-height:0}
.hero{display:flex;flex-direction:column;align-items:center;justify-content:center;padding:26px;overflow:auto;text-align:center;position:relative}.hero:before{content:"";position:absolute;inset:16px;border-radius:26px;border:1px solid rgba(49,230,176,.07);pointer-events:none}.state{font-size:26px;font-weight:750;letter-spacing:.4px;margin-bottom:18px}.state small{display:block;font-size:13px;font-weight:500;color:var(--sub);margin-top:5px;letter-spacing:0}
.call-button{width:188px;height:188px;border-radius:50%;border:0;color:#041e17;font-size:20px;font-weight:800;line-height:1.35;background:radial-gradient(circle at 35% 25%,#b6ffe9,var(--acc) 52%,#0aa97a);box-shadow:0 0 0 12px rgba(49,230,176,.08),0 0 55px rgba(49,230,176,.34),inset 0 -10px 24px rgba(0,0,0,.18);transition:transform .16s ease,box-shadow .16s ease}.call-button:hover{transform:translateY(-2px) scale(1.015)}.call-button.stop{background:radial-gradient(circle at 35% 25%,#ffd0d6,var(--bad) 55%,#c92f43);color:#fff;box-shadow:0 0 0 12px rgba(255,107,122,.08),0 0 55px rgba(255,107,122,.3),inset 0 -10px 24px rgba(0,0,0,.2)}
.meter-wrap{width:min(520px,92%);margin:24px auto 8px}.meter-label{display:flex;justify-content:space-between;color:var(--sub);font-size:12px;margin-bottom:7px}.meter{height:12px;border-radius:999px;border:1px solid var(--line);background:rgba(5,9,16,.68);overflow:hidden}.meter i{display:block;height:100%;width:0%;border-radius:inherit;background:linear-gradient(90deg,var(--acc),#84ffdc,var(--acc2));transition:width .08s linear}
.hero-note{color:var(--sub);font-size:13px;max-width:580px;margin:6px auto 20px}.quick-title{margin:4px 0 10px;color:var(--sub);font-size:13px}.quick-grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;width:min(680px,96%)}.chip{border:1px solid rgba(74,163,255,.3);border-radius:15px;background:linear-gradient(180deg,rgba(74,163,255,.13),rgba(124,108,255,.08));color:var(--fg);padding:12px 10px;min-height:52px}.chip:hover{border-color:rgba(49,230,176,.55);background:linear-gradient(180deg,rgba(49,230,176,.15),rgba(74,163,255,.1))}.chip small{display:block;color:var(--sub);font-size:11px;margin-top:2px}
.text-command{display:flex;gap:9px;width:min(680px,96%);margin-top:12px}.text-command input{flex:1;height:46px;border-radius:15px;border:1px solid var(--line);background:rgba(5,9,16,.7);color:var(--fg);padding:0 14px;outline:none}.text-command input:focus{border-color:rgba(49,230,176,.55)}.text-command button{height:46px;border:0;border-radius:15px;padding:0 16px;background:var(--acc);color:#03251c;font-weight:750}
.timeline{display:flex;flex-direction:column;overflow:hidden}.timeline-head{height:56px;display:flex;align-items:center;gap:10px;padding:0 16px;border-bottom:1px solid var(--line)}.timeline-head h2{font-size:16px;margin:0}.timeline-head span{color:var(--sub);font-size:12px}.timeline-head button{margin-left:auto}.chat{flex:1;overflow:auto;padding:16px;display:flex;flex-direction:column;gap:12px}.empty{margin:auto;color:var(--dim);text-align:center}.msg{display:grid;grid-template-columns:34px 1fr;gap:10px;max-width:92%}.msg .avatar{width:34px;height:34px;border-radius:12px;display:grid;place-items:center;font-weight:800;background:#1b2638;color:var(--sub)}.msg .body{border:1px solid var(--line);border-radius:16px;padding:10px 12px;background:rgba(17,26,42,.78);white-space:pre-wrap;word-break:break-word}.msg .meta{font-size:11px;color:var(--sub);margin-bottom:5px;display:flex;gap:8px;align-items:center}.msg.user{align-self:flex-end;grid-template-columns:1fr 34px}.msg.user .avatar{grid-column:2;background:var(--me);color:white}.msg.user .body{grid-column:1;grid-row:1;background:rgba(31,111,235,.23);border-color:rgba(74,163,255,.35)}.msg.assistant .avatar{background:rgba(124,108,255,.2);color:#c8c0ff}.msg.chief{align-self:center;width:min(760px,96%);max-width:96%}.msg.chief .avatar{background:rgba(49,230,176,.16);color:var(--acc)}.msg.chief .body{border-color:rgba(49,230,176,.34);background:linear-gradient(180deg,rgba(49,230,176,.1),rgba(18,28,45,.78))}.tier-tag{display:inline-flex;align-items:center;border-radius:999px;padding:1px 7px;background:rgba(49,230,176,.12);color:var(--acc);font-weight:700}.pending{color:var(--warn)}.errtext{color:var(--bad)}
.drawer{position:absolute;top:16px;right:16px;width:min(430px,calc(100vw - 32px));max-height:calc(100vh - 104px);overflow:auto;padding:16px;z-index:5;background:rgba(12,19,32,.96)}.drawer h2{font-size:16px;margin:0 0 12px}.drawer label{display:block;color:var(--sub);font-size:12px;margin:12px 0 5px}.drawer input[type=text],.drawer input[type=password],.drawer textarea,.drawer select{width:100%;border:1px solid var(--line);border-radius:12px;background:#08101c;color:var(--fg);padding:9px 10px;outline:none}.drawer textarea{min-height:130px;resize:vertical}.drawer .row{display:flex;gap:8px;align-items:center;margin-top:10px}.drawer .row button{border:1px solid var(--line);border-radius:12px;background:#182338;color:var(--fg);padding:8px 11px}.switch-row{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-top:14px;color:var(--fg)}.switch-row small{display:block;color:var(--sub);margin-top:2px}.switch{position:relative;width:46px;height:26px;flex:none}.switch input{opacity:0;width:0;height:0}.slider{position:absolute;inset:0;border-radius:999px;background:#263248;transition:.16s}.slider:before{content:"";position:absolute;width:20px;height:20px;border-radius:50%;left:3px;top:3px;background:#93a4bb;transition:.16s}.switch input:checked+.slider{background:rgba(49,230,176,.45)}.switch input:checked+.slider:before{transform:translateX(20px);background:var(--acc)}
#logPanel{width:min(560px,calc(100vw - 32px))}.log-count{color:var(--sub);font-size:12px;margin-bottom:8px}.log{height:55vh;overflow:auto;white-space:pre-wrap;font:12px/1.45 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;color:var(--sub);background:#070c14;border:1px solid var(--line);border-radius:12px;padding:10px}.log .in{color:#7ee2b8}.log .out{color:#9fb7ff}.log .err{color:var(--bad)}
@media(max-width:980px){body{overflow:auto}.topbar{height:auto;align-items:flex-start}.brand{min-width:0}.layout{height:auto;grid-template-columns:1fr}.timeline{min-height:54vh}.quick-grid{grid-template-columns:repeat(2,minmax(0,1fr))}.call-button{width:158px;height:158px;font-size:18px}.top-actions{margin-left:0}.topbar{flex-direction:column}}
</style>
</head>
<body>
<header class="topbar">
  <div class="brand"><div class="logo">智</div><div><h1>chief 语音幕僚控制台</h1><p>Sophon Live · 全双工语音 · 后端直连</p></div></div>
  <div class="top-actions">
    <span id="connPill" class="pill"><span class="dot"></span><span id="connText">未连接</span></span>
    <span id="chiefPill" class="pill"><span class="dot"></span><span id="chiefText">chief 未配置</span></span>
    <label class="voice-wrap">音色
      <select id="voice">
        <option value="chelsie" selected>chelsie</option>
        <option value="chelsie_zh">chelsie_zh</option>
        <option value="brand_zh">brand_zh</option>
        <option value="ryan_en">ryan_en</option>
      </select>
    </label>
    <button id="settingsToggle" class="ghost-btn" type="button">设置</button>
    <button id="logToggle" class="ghost-btn" type="button">协议日志</button>
  </div>
</header>
<main class="layout">
  <section class="panel hero">
    <div id="mainState" class="state">待机<small>点下面的大按钮，直接开口说话</small></div>
    <button id="go" class="call-button" type="button">开始与<br>chief 通话</button>
    <div class="meter-wrap"><div class="meter-label"><span>麦克风电平</span><span id="audioHint">16 kHz 全双工</span></div><div class="meter"><i id="mic"></i></div></div>
    <p class="hero-note">建议戴耳机。通话中可以直接问「磁盘还剩多少」「其他 bot 进度」「待办事项」；没开麦时也能用下面快捷指令单独查询。</p>
    <div class="quick-title">一键快捷指令</div>
    <div class="quick-grid">
      <button class="chip" type="button" data-task="全盘体检">全盘体检<small>整体状态总览</small></button>
      <button class="chip" type="button" data-task="磁盘与服务">磁盘与服务<small>存储、Orca、UU</small></button>
      <button class="chip" type="button" data-task="所有 Bot 进度">所有 Bot 进度<small>项目与工作区</small></button>
      <button class="chip" type="button" data-task="待办 Items">待办 Items<small>需要你决定的事</small></button>
    </div>
    <form id="textForm" class="text-command">
      <input id="textCmd" type="text" autocomplete="off" placeholder="直接打字发给 chief，例如：我现在最需要关注哪一件事？">
      <button type="submit">发给 chief</button>
    </form>
  </section>
  <section class="panel timeline">
    <div class="timeline-head"><h2>对话时间线</h2><span>我 / 智子 / chief 后台</span><button id="clearChat" class="ghost-btn" type="button">清空</button></div>
    <div id="chat" class="chat"><div class="empty">还没有对话。点「开始与 chief 通话」，或先点一颗快捷指令。</div></div>
  </section>
  <aside id="settingsPanel" class="panel drawer hidden">
    <h2>连接与人设设置</h2>
    <label>chief 桥接地址</label><input id="chiefurl" type="text" autocomplete="off" placeholder="http://网内地址:8785">
    <label>访问令牌（只保存在此浏览器）</label><input id="chieftoken" type="password" autocomplete="off" placeholder="粘贴令牌">
    <div class="row"><button id="chieftest" type="button">测试连接</button><button id="clearCfg" type="button">清除本地配置</button></div>
    <div class="switch-row"><div>智能自动委派<small>专治 4B 漏触发；默认开启</small></div><label class="switch"><input id="autoDeleg" type="checkbox" checked><span class="slider"></span></label></div>
    <label>智子前台人设</label><textarea id="ins">你是 chief 的语音前台智子。说话简短、自然、利落，像得力幕僚。主人要求查机器状态、磁盘、服务、项目或 Bot 进度、GitHub、Linear、Slack，或要求执行后台任务时，先用一句很短的口语回应，例如“好嘞，我查一下”，然后立刻调用 delegate。委派结果回来后，只根据真实结果自然转述，不要编造，不要逐字念长路径或网址。日常闲聊直接一两句回答。</textarea>
    <p class="hero-note" style="text-align:left;margin:12px 0 0">零摩擦链接格式：在网址后面加 #bridge=桥接地址&token=令牌。页面会立刻记住并清空地址栏令牌。</p>
  </aside>
  <aside id="logPanel" class="panel drawer hidden">
    <h2>协议日志</h2><div id="cnt" class="log-count"></div><div id="log" class="log"></div>
  </aside>
</main>
<script>
/* SOPHON_CHIEF_CONSOLE_V3 */
const PLUGIN_DEFAULT_BRIDGE_URL = __CHIEF_BRIDGE_URL_JSON__;
const $ = s => document.querySelector(s);
const WSURL = (location.protocol === "https:" ? "wss://" : "ws://") + location.host + location.pathname.replace(/[^/]*$/, "") + "v1/live/sessions";
let ws = null, ctx = null, stream = null, node = null, src = null, playT = 0, running = false;
let curUser = null, curAsst = null, lastUserVoice = 0, lastAssistantAudioAt = 0, waitingReply = false, lats = [];
let counts = {}, sophonSessionId = "";
let inputBuf = "", inputSettleTimer = null, nativeGraceTimer = null, chiefInflight = 0;
let handledDelegations = new Set(), nativeTasks = new Map(), autoCooldown = new Map(), transcriptLog = [];
const AUTO_KEY = "sophon.autoDelegation";
function lsGet(k) { try { return localStorage.getItem(k) || ""; } catch (e) { return ""; } }
function lsSet(k, v) { try { localStorage.setItem(k, v); } catch (e) {} }
function lsDel(k) { try { localStorage.removeItem(k); } catch (e) {} }
function esc(s) { return String(s || "").replace(/[&<>"]/g, c => ({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;"}[c])); }
function normTask(s) { return String(s || "").toLowerCase().replace(/[\s，。！？,.!?、：:；;「」『』“”"']/g, "").slice(0, 180); }
function sameTask(a, b) { const x = normTask(a), y = normTask(b); return !!x && !!y && (x === y || (x.length > 10 && y.includes(x)) || (y.length > 10 && x.includes(y))); }
function chiefEndpoint() { return (($("#chiefurl") && $("#chiefurl").value) || "").trim().replace(/\/+$/, ""); }
function chiefToken() { return (($("#chieftoken") && $("#chieftoken").value) || "").trim(); }
function setPill(el, text, cls) { el.className = "pill" + (cls ? " " + cls : ""); el.querySelector("span:last-child").textContent = text; }
function setConn(text, cls) { setPill($("#connPill"), text, cls); }
function setChief(text, cls) { setPill($("#chiefPill"), text, cls); }
function setMainState(text, hint) { $("#mainState").innerHTML = esc(text) + "<small>" + esc(hint || "") + "</small>"; }
function updateState() {
  if (chiefInflight > 0) { setMainState("chief 后台查询中", "真实命令或 chief 大脑正在处理"); return; }
  if (!running) { setMainState("待机", "点下面的大按钮，直接开口说话"); return; }
  if (performance.now() - lastUserVoice < 900) { setMainState("聆听中", "正在听你说"); return; }
  if (performance.now() - lastAssistantAudioAt < 900) { setMainState("智子播报中", "正在把 chief 的真实结果念给你"); return; }
  setMainState("对话中", "智子在线，可随时打断");
}
function log(dir, ev) {
  if (dir === "in") { counts[ev.type] = (counts[ev.type] || 0) + 1; $("#cnt").textContent = Object.entries(counts).map(([k, v]) => k.replace("session.", "") + " " + v).join(" · "); }
  if (/audio\.(append|delta)$/.test(ev.type) || /transcript\.delta$/.test(ev.type)) return;
  const d = document.createElement("div"); d.className = ev.type === "error" ? "err" : dir;
  const e = Object.assign({}, ev); delete e.event_id; if (e.session && e.session.instructions) e.session = Object.assign({}, e.session, {instructions: "…"});
  d.textContent = (dir === "in" ? "← " : "→ ") + new Date().toLocaleTimeString() + " " + JSON.stringify(e);
  $("#log").appendChild(d); $("#log").scrollTop = 1e9;
}
function send(ev) { if (!ws || ws.readyState !== 1) return false; ev.event_id = "ev_" + Math.random().toString(36).slice(2, 12); ws.send(JSON.stringify(ev)); log("out", ev); return true; }
function b64(u8) { let s = ""; for (let i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000)); return btoa(s); }
function median(a) { const s = [...a].sort((x, y) => x - y); return s.length ? s[Math.floor(s.length / 2)] : 0; }
function clearEmpty() { const e = $("#chat .empty"); if (e) e.remove(); }
function addMsg(role, text, meta) {
  clearEmpty();
  const who = role === "user" ? "我" : role === "assistant" ? "智子" : role === "chief" ? "chief 后台" : "系统";
  const icon = role === "user" ? "我" : role === "assistant" ? "智" : role === "chief" ? "幕" : "i";
  const wrap = document.createElement("div"); wrap.className = "msg " + role;
  wrap.innerHTML = `<div class="avatar">${icon}</div><div class="body"><div class="meta"><b>${who}</b><span>${esc(meta || new Date().toLocaleTimeString())}</span></div><div class="text"></div></div>`;
  wrap.querySelector(".text").textContent = text;
  $("#chat").appendChild(wrap); $("#chat").scrollTop = 1e9;
  return wrap;
}
function noteTranscript(role, delta) {
  if (!delta) return;
  const last = transcriptLog[transcriptLog.length - 1];
  if (last && last.role === role) last.text += delta; else transcriptLog.push({role, text: delta});
  if (transcriptLog.length > 12) transcriptLog.splice(0, transcriptLog.length - 12);
}
function recentTranscript() { return transcriptLog.slice(-10).map(x => ({role: x.role, text: x.text})); }
function tierLabel(tier) { return tier === "tier0-fast" ? "快通道" : tier === "tier1-llm" ? "chief 大脑" : tier === "tier2-handoff" ? "后台转交" : (tier || "chief"); }
function chiefCard(task, source) {
  const card = addMsg("chief", "chief 后台处理中…", "pending");
  card.dataset.task = task;
  const meta = card.querySelector(".meta span");
  const body = card.querySelector(".text");
  meta.innerHTML = `<span class="pending">${esc(source || "查询中")}</span>`;
  return {card, meta, body};
}
function finishChiefCard(slot, data, error) {
  if (error) {
    slot.meta.innerHTML = `<span class="errtext">查询失败</span>`;
    slot.body.textContent = error;
    return;
  }
  const ms = Number(data.latency_ms || 0);
  const sec = ms >= 1000 ? (ms / 1000).toFixed(1) + "s" : ms + "ms";
  slot.meta.innerHTML = `<span class="tier-tag">⚡ ${esc(sec)} · ${esc(tierLabel(data.tier))}</span>`;
  slot.body.textContent = data.reply || "chief 没有返回文字结果。";
}
async function pingChief() {
  const url = chiefEndpoint(), token = chiefToken();
  if (!url || !token) { setChief("chief 未配置", "warn"); return false; }
  setChief("chief 连接中…", "");
  const started = performance.now(); const ctrl = new AbortController(); const timer = setTimeout(() => ctrl.abort(), 6000);
  try {
    const resp = await fetch(url + "/api/ping", {headers: {Authorization: "Bearer " + token}, signal: ctrl.signal});
    const ms = Math.max(1, Math.round(performance.now() - started));
    if (resp.ok) { setChief(`chief 后台在线 (${ms} ms)`, "good"); return true; }
    setChief("chief 鉴权或地址错误", "bad"); return false;
  } catch (e) {
    setChief("chief 连接失败", "bad"); return false;
  } finally { clearTimeout(timer); }
}
function speechPayload(reply) {
  return "请把下面 chief 后台真实查询结论直接用自然口语念给主人，不要添加没有的信息：\n---\n" + reply;
}
function injectToLive(reply, delegationId) {
  if (!running || !ws || ws.readyState !== 1) return false;
  const ev = {type: "session.commentary.append", content: speechPayload(reply)};
  if (delegationId) ev.delegation_id = delegationId;
  return send(ev);
}
async function callChief(task, opts) {
  opts = opts || {};
  task = String(task || "").trim();
  if (!task) return null;
  const url = chiefEndpoint(), token = chiefToken();
  if (!url || !token) {
    addMsg("chief", "还没有配置 chief 桥接地址或访问令牌。请打开右上角「设置」，或使用带 #bridge=...&token=... 的书签链接。", "未配置");
    $("#settingsPanel").classList.remove("hidden");
    return null;
  }
  const key = normTask(task), now = Date.now();
  if (!opts.force) {
    const cool = autoCooldown.get(key) || 0;
    if (now - cool < 8000) return null;
    autoCooldown.set(key, now);
  }
  chiefInflight++; updateState();
  const slot = chiefCard(task, opts.source || "chief 查询中");
  const started = performance.now(); const ctrl = new AbortController(); const timer = setTimeout(() => ctrl.abort(), 30000);
  try {
    const resp = await fetch(url + "/api/delegate", {
      method: "POST",
      headers: {"Content-Type": "application/json", Authorization: "Bearer " + token},
      body: JSON.stringify({task, transcript: recentTranscript(), session_id: sophonSessionId || ""}),
      signal: ctrl.signal
    });
    const data = await resp.json().catch(() => ({}));
    if (!resp.ok || !data.ok || !data.reply) throw new Error((data && data.error) || ("HTTP " + resp.status));
    data.client_latency_ms = Math.round(performance.now() - started);
    finishChiefCard(slot, data, null);
    injectToLive(String(data.reply), opts.delegationId || "");
    return data;
  } catch (e) {
    const msg = "chief 调用失败：" + (e && e.message ? e.message : e);
    finishChiefCard(slot, null, msg);
    return null;
  } finally {
    clearTimeout(timer); chiefInflight = Math.max(0, chiefInflight - 1); updateState();
  }
}
function triggerIntent(text) {
  const s = String(text || "").toLowerCase();
  return /chief|奇夫|幕僚|帮我查|帮我看|磁盘|存储|空间|状态|进度|其他\s*bot|机器人|待办|item|服务|orca|uu\s*远程|重启|升级|清理|发给|转交|体检/.test(s);
}
function registerNativeTask(task) { nativeTasks.set(normTask(task), Date.now()); }
function nativeRecentlyCovers(task) {
  const now = Date.now();
  for (const [k, t] of nativeTasks.entries()) {
    if (now - t < 10000 && sameTask(k, task)) return true;
  }
  return false;
}
function maybeAutoDelegate(text) {
  if (!$("#autoDeleg").checked) return;
  const task = String(text || "").trim();
  if (task.length < 4 || !triggerIntent(task)) return;
  if (nativeRecentlyCovers(task)) return;
  callChief(task, {source: "智能自动委派"});
}
function settleInputSoon(immediate) {
  clearTimeout(inputSettleTimer); clearTimeout(nativeGraceTimer);
  const text = inputBuf.trim();
  if (!text) return;
  const pauseMs = immediate ? 0 : 1100;
  inputSettleTimer = setTimeout(() => {
    nativeGraceTimer = setTimeout(() => maybeAutoDelegate(text), 1200);
  }, pauseMs);
}
async function onDelegation(d) {
  if (!d || !d.id || handledDelegations.has(d.id)) return;
  handledDelegations.add(d.id);
  const task = d.task || (curUser && curUser.textContent) || inputBuf || "";
  registerNativeTask(task);
  await callChief(task, {source: "原生委派", delegationId: d.id});
}
async function start() {
  ctx = new AudioContext();
  stream = await navigator.mediaDevices.getUserMedia({audio: {echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1}});
  const code = `class P extends AudioWorkletProcessor{process(i){const c=i[0][0];if(c)this.port.postMessage(c.slice(0));return true}}registerProcessor("cap",P)`;
  await ctx.audioWorklet.addModule(URL.createObjectURL(new Blob([code], {type: "application/javascript"})));
  src = ctx.createMediaStreamSource(stream); node = new AudioWorkletNode(ctx, "cap"); src.connect(node);
  let acc = [], accN = 0, pos = 0; const ratio = ctx.sampleRate / 16000;
  node.port.onmessage = e => {
    const x = e.data; let s2 = 0; for (const v of x) s2 += v * v; const rms = Math.sqrt(s2 / x.length);
    $("#mic").style.width = Math.min(100, rms * 600) + "%";
    const now = performance.now();
    if (rms > 0.02) { lastUserVoice = now; waitingReply = true; updateState(); }
    const out = []; while (pos < x.length - 1) { const i = Math.floor(pos), f = pos - i; out.push(x[i] * (1 - f) + x[i + 1] * f); pos += ratio; } pos -= x.length;
    acc.push(out); accN += out.length;
    if (accN >= 640 && ws && ws.readyState === 1 && running) {
      const pcm = new Int16Array(accN); let k = 0; for (const a of acc) for (const v of a) pcm[k++] = Math.max(-32768, Math.min(32767, v * 32767));
      acc = []; accN = 0; send({type: "session.input_audio.append", audio: b64(new Uint8Array(pcm.buffer))});
    }
  };
  ws = new WebSocket(WSURL);
  ws.onopen = () => {
    setConn("连接中…", "warn");
    const session = {model: "gpt-live-1", audio: {format: {type: "audio/pcm", rate: 16000}, output: {voice: $("#voice").value}}, store: false, instructions: $("#ins").value, delegation: {type: "client"}};
    send({type: "session.start", session});
  };
  ws.onmessage = e => onEvent(JSON.parse(e.data));
  ws.onclose = () => { setConn("已断开", "bad"); stop(true); };
  ws.onerror = () => setConn("连接出错", "bad");
}
function onEvent(ev) {
  log("in", ev);
  const t = ev.type;
  if (t === "session.started") {
    running = true; sophonSessionId = ev.session.id || ""; setConn("通话中", "good"); playT = ctx.currentTime + 0.1; updateState();
  } else if (t === "session.output_audio.delta") {
    const u8 = Uint8Array.from(atob(ev.delta), c => c.charCodeAt(0)); const pcm = new Int16Array(u8.buffer);
    const f = new Float32Array(pcm.length); let peak = 0; for (let i = 0; i < pcm.length; i++) { f[i] = pcm[i] / 32768; peak = Math.max(peak, Math.abs(pcm[i])); }
    const buf = ctx.createBuffer(1, f.length, 16000); buf.copyToChannel(f, 0);
    const s = ctx.createBufferSource(); s.buffer = buf; s.connect(ctx.destination);
    if (playT < ctx.currentTime + 0.02) playT = ctx.currentTime + 0.04;
    if (playT > ctx.currentTime + 0.6) playT = ctx.currentTime + 0.12;
    s.start(playT);
    if (peak > 600) {
      const at = performance.now() + (playT - ctx.currentTime) * 1000;
      if (waitingReply && performance.now() - lastUserVoice < 6000) { const l = (at - lastUserVoice) / 1000; if (l > 0 && l < 8) lats.push(l); waitingReply = false; }
      lastAssistantAudioAt = performance.now(); setMainState("智子播报中", "正在把 chief 的真实结果念给你");
    }
    playT += buf.duration;
  } else if (t === "session.input_transcript.delta") {
    if (!curUser || curAsst) { curUser = addMsg("user", "", "聆听中"); curAsst = null; inputBuf = ""; }
    curUser.querySelector(".text").textContent += ev.delta; noteTranscript("user", ev.delta); inputBuf += ev.delta; waitingReply = true; updateState();
    settleInputSoon(false);
  } else if (t === "session.output_transcript.delta") {
    if (!curAsst) curAsst = addMsg("assistant", "", "智子");
    curAsst.querySelector(".text").textContent += ev.delta; noteTranscript("assistant", ev.delta); curUser = null; $("#chat").scrollTop = 1e9;
    settleInputSoon(true);
  } else if (t === "session.delegation.created") {
    curAsst = null; onDelegation(ev.delegation);
  } else if (t === "error") {
    addMsg("system", "错误：" + ((ev.error && ev.error.message) || "未知错误"), "协议错误");
  } else if (t === "session.closed") {
    setConn("会话已结束", "warn");
  }
}
function stop(fromClose) {
  running = false; sophonSessionId = "";
  try { if (!fromClose && ws && ws.readyState === 1) send({type: "session.close"}); } catch (e) {}
  try { ws && !fromClose && ws.close(); } catch (e) {}
  try { stream && stream.getTracks().forEach(tr => tr.stop()); } catch (e) {}
  try { ctx && ctx.close(); } catch (e) {}
  ws = null; ctx = null; stream = null; $("#go").innerHTML = "开始与<br>chief 通话"; $("#go").className = "call-button"; $("#mic").style.width = "0"; inputBuf = ""; updateState();
}
function applyHashConfig() {
  if (!location.hash || location.hash.length < 2) return;
  const params = new URLSearchParams(location.hash.slice(1));
  const bridge = params.get("bridge"), token = params.get("token");
  if (bridge) { $("#chiefurl").value = bridge; lsSet("sophon.chiefBridgeUrl", bridge); }
  if (token) { $("#chieftoken").value = token; lsSet("sophon.chiefBridgeToken", token); }
  history.replaceState(null, "", location.pathname + location.search);
  setTimeout(pingChief, 30);
}
function initControls() {
  $("#chiefurl").value = lsGet("sophon.chiefBridgeUrl") || PLUGIN_DEFAULT_BRIDGE_URL || "";
  $("#chieftoken").value = lsGet("sophon.chiefBridgeToken");
  $("#chiefurl").addEventListener("change", () => { lsSet("sophon.chiefBridgeUrl", $("#chiefurl").value.trim()); pingChief(); });
  $("#chieftoken").addEventListener("change", () => { lsSet("sophon.chiefBridgeToken", $("#chieftoken").value.trim()); pingChief(); });
  $("#chieftest").addEventListener("click", pingChief);
  $("#clearCfg").addEventListener("click", () => { lsDel("sophon.chiefBridgeUrl"); lsDel("sophon.chiefBridgeToken"); $("#chiefurl").value = ""; $("#chieftoken").value = ""; setChief("chief 未配置", "warn"); });
  const auto = lsGet(AUTO_KEY); $("#autoDeleg").checked = auto !== "0";
  $("#autoDeleg").addEventListener("change", () => lsSet(AUTO_KEY, $("#autoDeleg").checked ? "1" : "0"));
  $("#settingsToggle").addEventListener("click", () => { $("#settingsPanel").classList.toggle("hidden"); $("#logPanel").classList.add("hidden"); });
  $("#logToggle").addEventListener("click", () => { $("#logPanel").classList.toggle("hidden"); $("#settingsPanel").classList.add("hidden"); });
  $("#clearChat").addEventListener("click", () => { $("#chat").innerHTML = ""; });
  document.querySelectorAll(".chip").forEach(btn => btn.addEventListener("click", () => callChief(btn.dataset.task, {source: "快捷指令", force: true})));
  $("#textForm").addEventListener("submit", ev => {
    ev.preventDefault();
    const text = $("#textCmd").value.trim(); if (!text) return;
    addMsg("user", text, "文字指令"); $("#textCmd").value = "";
    callChief(text, {source: "文字指令", force: true});
  });
  $("#go").onclick = async () => {
    if (ws) { stop(false); setConn("已结束", "warn"); return; }
    $("#go").innerHTML = "挂断"; $("#go").className = "call-button stop";
    try { await start(); } catch (e) { setConn("启动失败", "bad"); addMsg("system", "启动失败：" + (e && e.message ? e.message : e), "麦克风或连接"); stop(true); }
  };
}
initControls();
applyHashConfig();
setChief(chiefEndpoint() && chiefToken() ? "chief 待测试" : "chief 未配置", chiefEndpoint() && chiefToken() ? "" : "warn");
if (chiefEndpoint() && chiefToken()) pingChief();
setInterval(pingChief, 15000);
setInterval(updateState, 500);
updateState();
</script>
</body>
</html>
SOPHON_CHIEF_CONSOLE_HTML
  python3 - "$REPO_DIR/live/sophon_live/static/index.html" "$CHIEF_BRIDGE_URL" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
url = (sys.argv[2] if len(sys.argv) > 2 else "").strip()
s = path.read_text(encoding="utf-8")
s = s.replace("__CHIEF_BRIDGE_URL_JSON__", json.dumps(url, ensure_ascii=False), 1)
path.write_text(s, encoding="utf-8")
PY

  python3 - "$REPO_DIR/live/start_live.sh" <<'PYCPUPATCH'
import sys
from pathlib import Path
path = Path(sys.argv[1])
s = path.read_text(encoding="utf-8")
old = "GPU=${GPU:-0}"
if old in s:
    path.write_text(s.replace(old, "GPU=${GPU-0}", 1), encoding="utf-8")
    print("start_live empty-GPU fallback patch applied")
PYCPUPATCH

  echo "[live] Patching sophon_live gateway: CPU-ASR fallback + unbound commentary speech..."
  python3 - "$REPO_DIR/live/sophon_live/gateway.py" <<'SOPHON_PATCH_GATEWAY_PY'
#!/usr/bin/env python3
"""Idempotent Sophon Live gateway patches used by scripts/run.sh."""
import sys
from pathlib import Path

path = Path(sys.argv[1])
s = path.read_text(encoding="utf-8")

if "SOPHON_CHIEF_CPU_ASR_V1" not in s:
    old = '''    def __init__(self, path: str, device: str = "cuda"):
        import torch
        import transformers
        self.torch = torch
        self.proc = transformers.AutoProcessor.from_pretrained(path)
        self.model = transformers.AutoModelForMultimodalLM.from_pretrained(path, torch_dtype=torch.bfloat16).to(device).eval()
        self.device = device
'''
    new = '''    def __init__(self, path: str, device: str = "cuda"):
        import torch
        import transformers
        # SOPHON_CHIEF_CPU_ASR_V1: CUDA_VISIBLE_DEVICES="" makes CUDA unavailable;
        # in that case run the small 0.6B ASR on CPU instead of crashing an L4 session.
        self.torch = torch
        self.device = device if (device != "cuda" or torch.cuda.is_available()) else "cpu"
        self.dtype = torch.bfloat16 if self.device.startswith("cuda") else torch.float32
        self.proc = transformers.AutoProcessor.from_pretrained(path)
        self.model = transformers.AutoModelForMultimodalLM.from_pretrained(path, torch_dtype=self.dtype).to(self.device).eval()
'''
    if old not in s:
        raise SystemExit("ASR constructor block not found")
    s = s.replace(old, new, 1)
    old_call = 'inp = self.proc.apply_transcription_request(audio=a16k).to(self.device, self.torch.bfloat16)'
    new_call = 'inp = self.proc.apply_transcription_request(audio=a16k).to(self.device, self.dtype)'
    if old_call not in s:
        raise SystemExit("ASR dtype call not found")
    s = s.replace(old_call, new_call, 1)

if "SOPHON_CHIEF_UNBOUND_SAY_V1" not in s:
    old = '''            if d is None:
                log.warning("%s with unknown delegation_id=%s is accepted but has no effect", t, did); return
'''
    new = '''            if d is None:
                # SOPHON_CHIEF_UNBOUND_SAY_V1: the chief console's fallback channel may send
                # commentary without a model-created delegation. Treat text after the --- marker
                # as verbatim speech so a missed 4B delegation can still be spoken aloud.
                if kind == "commentary" and content.strip() and self.engine is not None:
                    spoken = content.strip()
                    if "\\n---\\n" in spoken:
                        spoken = spoken.split("\\n---\\n", 1)[1].strip()
                    ok = await self.engine.say(spoken)
                    log.info("unbound commentary -> direct say ok=%s (%d chars)", ok, len(spoken))
                else:
                    log.warning("%s with unknown delegation_id=%s is accepted but has no effect", t, did)
                return
'''
    if old not in s:
        raise SystemExit("unbound commentary block not found")
    s = s.replace(old, new, 1)

path.write_text(s, encoding="utf-8")
print("gateway patches applied")
SOPHON_PATCH_GATEWAY_PY

  write_status "running" "live" "0.22" "Pre-downloading Qwen3 ASR 0.6B (stable mode)..."
  echo "[live] Pre-downloading Qwen/Qwen3-ASR-0.6B-hf into the Hugging Face cache..."
  if ! HF_HUB_DOWNLOAD_TIMEOUT=30 "$FLASH_DIR/.venv/bin/hf" download "Qwen/Qwen3-ASR-0.6B-hf" --max-workers 1 >"$RUN_DIR/asr-download.log" 2>&1; then
    echo "[live] standard ASR download did not finish; retrying once..."
    HF_HUB_DOWNLOAD_TIMEOUT=30 "$FLASH_DIR/.venv/bin/hf" download "Qwen/Qwen3-ASR-0.6B-hf" --max-workers 1 >>"$RUN_DIR/asr-download.log" 2>&1 \
      || fail "Failed to pre-download Qwen/Qwen3-ASR-0.6B-hf (see asr-download.log)."
  fi

  write_status "running" "live" "0.28" "Starting Live gateway on port $LIVE_PORT..."
  echo "[live] Starting sophon_live gateway on port $LIVE_PORT..."
  live_t0=$(date +%s)

  launch_and_wait_live() {
    local mode="$1"
    local gpu_value="$2"
    (
      cd "$REPO_DIR/live"
      echo "[live] start attempt mode=$mode GPU='${gpu_value}' (empty GPU means CUDA_VISIBLE_DEVICES is empty: CPU ASR, zero VRAM)"
      env GPU="$gpu_value" BUILD=flash PORT="$API_PORT" LIVE_PORT="$LIVE_PORT" SOPHON_LIVE_ALLOW_ORIGINS="http://127.0.0.1:$LIVE_PORT,http://localhost:$LIVE_PORT" bash start_live.sh
    ) >"$RUN_DIR/live-start-${mode}.log" 2>&1 &
    LIVE_LAUNCH_PID=$!
    local pid="$LIVE_LAUNCH_PID"
    while kill -0 "$pid" 2>/dev/null; do
      elapsed=$(( $(date +%s) - live_t0 ))
      prog=$(awk -v e="$elapsed" 'BEGIN{p=0.30+(e/180.0)*0.58; if(p>0.88) p=0.88; printf "%.2f", p}')
      mins=$(( elapsed / 60 ))
      secs=$(( elapsed % 60 ))
      write_status "running" "live" "$prog" "Loading Live ASR and starting gateway (${mins}m ${secs}s)..."
      sleep 5
    done
    wait "$pid"
    local rc=$?
    LIVE_LAUNCH_PID=""
    return "$rc"
  }

  LIVE_ASR_MODE="gpu"
  if ! launch_and_wait_live "gpu" "0"; then
    cat "$RUN_DIR/live-start-gpu.log" 2>/dev/null || true
    tail -n 40 "$REPO_DIR/live/logs/live_${LIVE_PORT}.log" 2>/dev/null || true
    if grep -Eiq 'CUDA out of memory|OutOfMemoryError|显存不足|cuda.*memory|CUBLAS|CUDNN|out of memory' "$RUN_DIR/live-start-gpu.log" "$REPO_DIR/live/logs/live_${LIVE_PORT}.log" 2>/dev/null; then
      echo "[live] GPU ASR hit an out-of-memory error; retrying with CUDA_VISIBLE_DEVICES empty (CPU ASR, zero VRAM)."
      write_status "running" "live" "0.34" "GPU ASR out of memory; retrying with zero-VRAM CPU ASR..."
      if ! launch_and_wait_live "cpu-asr" ""; then
        cat "$RUN_DIR/live-start-cpu-asr.log" 2>/dev/null || true
        tail -n 40 "$REPO_DIR/live/logs/live_${LIVE_PORT}.log" 2>/dev/null || true
        fail "Sophon Live gateway failed even with CPU ASR fallback (see logs/live_${LIVE_PORT}.log)."
      fi
      LIVE_ASR_MODE="cpu"
    else
      fail "Sophon Live gateway failed to start (see logs/live_${LIVE_PORT}.log)."
    fi
  fi
  cat "$RUN_DIR/live-start-gpu.log" 2>/dev/null || true
  [ "$LIVE_ASR_MODE" = "cpu" ] && cat "$RUN_DIR/live-start-cpu-asr.log" 2>/dev/null || true

  live_ok=0
  for _ in $(seq 1 20); do
    if curl -fsS -m 2 "http://127.0.0.1:$LIVE_PORT/" 2>/dev/null | grep -q 'SOPHON_CHIEF_CONSOLE_V3'; then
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

OUTPUTS_JSON=$(python3 - "$GPU_NAME" "$GPU_MEM_MIB" "$CACHE_MODE" "$SERVED_MODEL" "$LANGUAGE" "$WEB_PORT" "$API_PORT" "$LIVE_PORT" "$LIVE_ACTIVE" "${LIVE_ASR_MODE:-disabled}" <<'PY'
import json, sys
gpu, mem, mode, model, lang, wport, aport, lport, live_active, live_asr_mode = sys.argv[1:11]
print(json.dumps({
    "gpu": f"{gpu} ({mem} MiB)",
    "cache_source": mode,
    "model": model,
    "language": lang,
    "web_port": int(wport),
    "api_port": int(aport),
    "live_enabled": live_active == "1",
    "live_port": int(lport),
    "live_asr_mode": live_asr_mode,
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
