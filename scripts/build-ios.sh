#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IOS_DIR="$ROOT/apps/ios"
GEN_DIR="$IOS_DIR/Generated"
FW_OUT="$IOS_DIR/Frameworks/MurmurCore.xcframework"

mkdir -p "$GEN_DIR" "$IOS_DIR/Frameworks"

echo "==> Building staticlibs for iOS device (aarch64-apple-ios) and Simulator (aarch64-apple-ios-sim)..."
cargo build --release --target aarch64-apple-ios -p murmur-ffi
cargo build --release --target aarch64-apple-ios-sim -p murmur-ffi

echo "==> Generating Swift UniFFI bindings..."
cargo run -p murmur-ffi --bin uniffi-bindgen -- \
  generate --library "$ROOT/target/aarch64-apple-ios/release/libmurmur_ffi.a" \
  --language swift \
  --out-dir "$GEN_DIR"

mkdir -p "$GEN_DIR/headers"
cp "$GEN_DIR/murmur_ffiFFI.h" "$GEN_DIR/headers/"
cp "$GEN_DIR/murmur_ffiFFI.modulemap" "$GEN_DIR/headers/module.modulemap"

echo "==> Creating MurmurCore.xcframework..."
rm -rf "$FW_OUT"
xcodebuild -create-xcframework \
  -library "$ROOT/target/aarch64-apple-ios/release/libmurmur_ffi.a" -headers "$GEN_DIR/headers" \
  -library "$ROOT/target/aarch64-apple-ios-sim/release/libmurmur_ffi.a" -headers "$GEN_DIR/headers" \
  -output "$FW_OUT"

echo "Done! XCFramework ready at $FW_OUT and Swift bindings in $GEN_DIR/murmur_ffi.swift"
