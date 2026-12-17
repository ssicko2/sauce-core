#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
app="$root/apps/sauce-ios"
out="$app/Generated"
bindings="$out/Bindings"
headers="$out/Headers"
framework="$out/SauceCoreFFI.xcframework"
export CARGO_TARGET_DIR="$root/target"

# Keep the host build and its generator on the macOS SDK.
cargo build --locked --release -p sauce-ffi --lib
rm -rf "$bindings"
mkdir -p "$bindings"
cargo run --locked --release -p sauce-ffi --bin uniffi-bindgen -- generate \
  --library "$CARGO_TARGET_DIR/release/libsauce_ffi.dylib" \
  --language swift --out-dir "$bindings" --no-format

export IPHONEOS_DEPLOYMENT_TARGET=17.0
cargo build --release -p sauce-ffi --target aarch64-apple-ios --lib --locked
library="$CARGO_TARGET_DIR/aarch64-apple-ios/release/libsauce_ffi.a"
xcrun lipo "$library" -verify_arch arm64

rm -rf "$headers" "$framework"
mkdir -p "$headers"
cp "$bindings/sauce_ffiFFI.h" crates/sauce-ffi/include/sauce_audio_rt.h "$headers/"
# Preserve UniFFI's Darwin and builtin module declarations. Only one map is
# visible to Clang in the XCFramework's Headers directory.
grep -q '^module sauce_ffiFFI ' "$bindings/sauce_ffiFFI.modulemap"
cp "$bindings/sauce_ffiFFI.modulemap" "$headers/module.modulemap"
cat >> "$headers/module.modulemap" <<'MODULE'

module sauce_audio_rt {
    header "sauce_audio_rt.h"
    export *
}
MODULE

xcodebuild -create-xcframework -library "$library" -headers "$headers" -output "$framework"
mkdir -p "$app/Sources/Generated"
cp "$bindings/sauce_ffi.swift" "$app/Sources/Generated/sauce_ffi.swift"

# Check the device bridge before XcodeGen. Xcode resolves the ONNX Runtime
# package and type-checks the complete app during the subsequent build.
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
xcrun --sdk iphoneos swiftc -typecheck -parse-as-library -swift-version 5 \
  -target arm64-apple-ios17.0 -sdk "$sdk" -module-name SauceApp \
  -I "$framework/ios-arm64/Headers" \
  "$app"/Sources/Generated/*.swift
xcrun --sdk iphoneos swiftc -frontend -parse -swift-version 5 \
  -target arm64-apple-ios17.0 -sdk "$sdk" \
  "$app"/Sources/*.swift "$app"/Sources/{Core,Views}/*.swift
