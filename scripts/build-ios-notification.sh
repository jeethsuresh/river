#!/usr/bin/env bash
set -euo pipefail
export PATH="$HOME/.cargo/bin:$PATH"
repo="$(cd "$PROJECT_DIR/../.." && pwd)"
manifest="$repo/client/packages/river_matrix/rust/Cargo.toml"
export CARGO_TARGET_DIR="$repo/client/build/notification-rust"
mode=release
if [[ "$CONFIGURATION" == Debug ]]; then mode=debug; fi
libraries=()
for arch in $ARCHS; do
  case "$PLATFORM_NAME:$arch" in
    iphoneos:arm64) target=aarch64-apple-ios ;;
    iphonesimulator:arm64) target=aarch64-apple-ios-sim ;;
    iphonesimulator:x86_64) target=x86_64-apple-ios ;;
    *) echo "Unsupported notification architecture: $PLATFORM_NAME:$arch" >&2; exit 1 ;;
  esac
  rustup target add --toolchain 1.96.0 "$target"
  # macOS ships Bash 3.2, where nounset rejects an empty array expansion.
  cargo_arguments=(build --locked --manifest-path "$manifest" --target "$target")
  if [[ "$mode" == release ]]; then cargo_arguments+=(--release); fi
  cargo +1.96.0 "${cargo_arguments[@]}"
  libraries+=("$CARGO_TARGET_DIR/$target/$mode/libriver_matrix_core.a")
done
mkdir -p "$BUILT_PRODUCTS_DIR/NotificationRust"
xcrun lipo -create "${libraries[@]}" -output "$BUILT_PRODUCTS_DIR/NotificationRust/libriver_matrix_core.a"
