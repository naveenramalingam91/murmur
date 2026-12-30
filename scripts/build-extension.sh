#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXT_SRC="$ROOT/apps/extension"
DIST="$EXT_SRC/dist"
CHROME_DIR="$DIST/chrome"
FIREFOX_DIR="$DIST/firefox"

VERSION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$EXT_SRC/manifest.json")

rm -rf "$DIST"
mkdir -p "$CHROME_DIR/wasm" "$CHROME_DIR/models" "$FIREFOX_DIR/wasm" "$FIREFOX_DIR/models"

copy_common() {
  local target="$1"
  cp "$EXT_SRC/background.js" \
     "$EXT_SRC/content.js" \
     "$EXT_SRC/content.css" \
     "$EXT_SRC/postprocess.js" \
     "$EXT_SRC/offscreen.html" \
     "$EXT_SRC/offscreen.js" \
     "$EXT_SRC/popup.html" \
     "$EXT_SRC/popup.js" \
     "$target/"
  cp "$ROOT/web/tinyasr.wasm" "$ROOT/web/tinyasr-relaxed.wasm" "$target/wasm/"
  cp "$ROOT/models/manifest.json" \
     "$ROOT/models/silero_vad.onnx.gz" \
     "$ROOT/models/tinypar.tpar.gz" \
     "$target/models/"
}

copy_common "$CHROME_DIR"
cp "$EXT_SRC/manifest.json" "$CHROME_DIR/manifest.json"

copy_common "$FIREFOX_DIR"
cp "$EXT_SRC/manifest.firefox.json" "$FIREFOX_DIR/manifest.json"

if command -v zip >/dev/null 2>&1; then
  (cd "$CHROME_DIR" && zip -qr "$DIST/murmur-extension-chrome-v${VERSION}.zip" .)
  (cd "$FIREFOX_DIR" && zip -qr "$DIST/murmur-extension-firefox-v${VERSION}.zip" .)
else
  python3 - "$CHROME_DIR" "$DIST/murmur-extension-chrome-v${VERSION}.zip" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
    for root, _, files in os.walk(src):
        for f in files:
            p = os.path.join(root, f)
            zf.write(p, os.path.relpath(p, src))
PY
  python3 - "$FIREFOX_DIR" "$DIST/murmur-extension-firefox-v${VERSION}.zip" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
    for root, _, files in os.walk(src):
        for f in files:
            p = os.path.join(root, f)
            zf.write(p, os.path.relpath(p, src))
PY
fi

echo "Built Murmur MV3 browser extensions (v${VERSION}):"
ls -lh "$DIST"/*.zip
du -sh "$CHROME_DIR" "$FIREFOX_DIR"
