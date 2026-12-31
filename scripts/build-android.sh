#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
JNI_OUT="$ROOT/apps/android/app/src/main/jniLibs"
KT_OUT="$ROOT/apps/android/app/src/main/java"

echo "==> Building libmurmur_ffi.so for Android (arm64-v8a, armeabi-v7a)..."
export CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_RUSTFLAGS="${CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_RUSTFLAGS:-} -C target-feature=+neon"
cargo ndk \
  -t arm64-v8a \
  -t armeabi-v7a \
  -o "$JNI_OUT" \
  build --release -p murmur-ffi

echo "==> Generating Kotlin UniFFI bindings..."
cargo run -p murmur-ffi --bin uniffi-bindgen -- \
  generate --library "$JNI_OUT/arm64-v8a/libmurmur_ffi.so" \
  --language kotlin \
  --out-dir "$KT_OUT"

echo "Done! JNI libs at $JNI_OUT and Kotlin bindings at $KT_OUT/uniffi/murmur_ffi/"
