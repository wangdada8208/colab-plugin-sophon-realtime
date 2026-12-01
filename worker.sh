#!/usr/bin/env bash
# Lightweight bootstrapper (<1 KB) so Colab Jupyter WebSocket upload never stalls.
set -euo pipefail

RUN_DIR="${PLUGIN_RUN_DIR:-/tmp/sophon-plugin-run}"
STATUS_FILE="${PLUGIN_STATUS_FILE:-$RUN_DIR/status.json}"
HEARTBEAT_FILE="${PLUGIN_HEARTBEAT:-$RUN_DIR/heartbeat}"
mkdir -p "$RUN_DIR"
date -u +%s > "$HEARTBEAT_FILE" 2>/dev/null || true

printf '{"state":"running","stage":"check","progress":0.05,"message":"Fetching Sophon worker script..."}\n' > "$STATUS_FILE.tmp"
mv -f "$STATUS_FILE.tmp" "$STATUS_FILE"

RAW_URL="https://raw.githubusercontent.com/wangdada8208/colab-plugin-sophon-realtime/main/scripts/run.sh"
TARGET="$RUN_DIR/run.sh"

if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 60 "$RAW_URL" -o "$TARGET.tmp" 2>"$RUN_DIR/fetch.log"; then
  rm -rf "$RUN_DIR/plugin-repo"
  git clone --depth 1 https://github.com/wangdada8208/colab-plugin-sophon-realtime "$RUN_DIR/plugin-repo" >>"$RUN_DIR/fetch.log" 2>&1
  cp "$RUN_DIR/plugin-repo/scripts/run.sh" "$TARGET.tmp"
fi

chmod +x "$TARGET.tmp"
mv -f "$TARGET.tmp" "$TARGET"
exec bash "$TARGET"
