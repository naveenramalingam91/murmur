#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXT_SRC="$ROOT/apps/extension"
DIST="$EXT_SRC/dist"

rm -rf "$DIST"
mkdir -p "$DIST/wasm" "$DIST/models"

cp "$EXT_SRC/manifest.json" \
   "$EXT_SRC/background.js" \
   "$EXT_SRC/content.js" \
   "$EXT_SRC/content.css" \
   "$EXT_SRC/postprocess.js" \
   "$EXT_SRC/offscreen.html" \
   "$EXT_SRC/offscreen.js" \
   "$EXT_SRC/popup.html" \
   "$EXT_SRC/popup.js" \
   "$DIST/"

cp "$ROOT/web/tinyasr.wasm" "$ROOT/web/tinyasr-relaxed.wasm" "$DIST/wasm/"
cp "$ROOT/models/manifest.json" \
   "$ROOT/models/silero_vad.onnx.gz" \
   "$ROOT/models/tinypar.tpar.gz" \
   "$DIST/models/"

echo "Built unpacked Murmur MV3 extension at: $DIST"
du -sh "$DIST"
