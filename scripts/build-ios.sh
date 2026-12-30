#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IOS_DIR="$ROOT/apps/ios"
GEN_DIR="$IOS_DIR/Generated"
SWIFT_DIR="$GEN_DIR/Swift"
HDR_DIR="$GEN_DIR/Headers"
FW_OUT="$IOS_DIR/Frameworks/MurmurCore.xcframework"

rm -rf "$GEN_DIR" "$FW_OUT"
mkdir -p "$SWIFT_DIR" "$HDR_DIR" "$IOS_DIR/Frameworks"

echo "==> Building staticlibs for iOS device (aarch64-apple-ios) and Simulator (aarch64-apple-ios-sim)..."
cargo build --release --target aarch64-apple-ios -p murmur-ffi
cargo build --release --target aarch64-apple-ios-sim -p murmur-ffi

echo "==> Generating Swift UniFFI bindings..."
cargo run -p murmur-ffi --bin uniffi-bindgen -- \
  generate --library "$ROOT/target/aarch64-apple-ios/release/libmurmur_ffi.a" \
  --language swift \
  --out-dir "$GEN_DIR/raw"

cp "$GEN_DIR/raw/murmur_ffi.swift" "$SWIFT_DIR/murmur_ffi.swift"
cp "$GEN_DIR/raw/murmur_ffiFFI.h" "$HDR_DIR/murmur_ffiFFI.h"
cp "$GEN_DIR/raw/murmur_ffiFFI.modulemap" "$HDR_DIR/module.modulemap"

echo "==> Creating MurmurCore.xcframework..."
xcodebuild -create-xcframework \
  -library "$ROOT/target/aarch64-apple-ios/release/libmurmur_ffi.a" -headers "$HDR_DIR" \
  -library "$ROOT/target/aarch64-apple-ios-sim/release/libmurmur_ffi.a" -headers "$HDR_DIR" \
  -output "$FW_OUT"

echo "Done! XCFramework ready at $FW_OUT and Swift bindings at $SWIFT_DIR/murmur_ffi.swift"
