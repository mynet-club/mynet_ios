#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-iphonesimulator}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
AGENT_DIR="${ROOT_DIR}/agent_bridge"
GO_BIN="${GO_BIN:-go}"

case "${MODE}" in
  iphoneos)
    GOARCH_TARGET="arm64"
    SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
    CC_BIN="$(xcrun --sdk iphoneos --find clang)"
    ARCH_FLAGS="-arch arm64 -miphoneos-version-min=15.0"
    OUT_DIR="${ROOT_DIR}/dist/ios-arm64"
    ;;
  iphonesimulator)
    SIM_ARCH="${SIM_ARCH:-$(uname -m)}"
    if [ "${SIM_ARCH}" = "arm64" ]; then GOARCH_TARGET="arm64"; else GOARCH_TARGET="amd64"; fi
    SDK_PATH="$(xcrun --sdk iphonesimulator --show-sdk-path)"
    CC_BIN="$(xcrun --sdk iphonesimulator --find clang)"
    ARCH_FLAGS="-arch ${SIM_ARCH} -mios-simulator-version-min=15.0"
    OUT_DIR="${ROOT_DIR}/dist/ios-sim-${SIM_ARCH}"
    ;;
  *)
    echo "Usage: $0 [iphoneos|iphonesimulator]" >&2
    exit 1
    ;;
esac

case "$MODE/$GOARCH_TARGET" in
  iphoneos/*) rust_target=aarch64-apple-ios ;;
  iphonesimulator/arm64) rust_target=aarch64-apple-ios-sim ;;
  *) rust_target=x86_64-apple-ios ;;
esac
xfer_dir="${XFER_DIR:-$ROOT_DIR/../mynet_xfer}"
cargo_bin="${CARGO:-cargo}"
if [[ -z "${CARGO:-}" && -x "$HOME/.cargo/bin/cargo" ]]; then
    export PATH="$HOME/.cargo/bin:$PATH"
fi
target_dir="${CARGO_TARGET_DIR:-$xfer_dir/target}"
[[ "$target_dir" == /* ]] || target_dir="$PWD/$target_dir"
(cd "$xfer_dir" && IPHONEOS_DEPLOYMENT_TARGET=15.0 "$cargo_bin" build --locked --release --target-dir "$target_dir" --target "$rust_target" -p xfer-ffi)
xfer_lib="$target_dir/$rust_target/release"
mkdir -p "${OUT_DIR}"
cd "${AGENT_DIR}"
export CGO_ENABLED=1
export GOOS=ios
export GOARCH="${GOARCH_TARGET}"
export CC="${CC_BIN}"
export CGO_CFLAGS="${ARCH_FLAGS} -isysroot ${SDK_PATH}"
export CGO_LDFLAGS="-L$xfer_lib ${ARCH_FLAGS} -isysroot ${SDK_PATH}"

echo "==> Building libmynet_agent.a (${MODE}/${GOARCH_TARGET})..."
"${GO_BIN}" build -tags mynet_xfer -buildmode=c-archive -o "${OUT_DIR}/libmynet_agent.a" .
xcrun libtool -static -o "$OUT_DIR/combined.a" "$OUT_DIR/libmynet_agent.a" "$xfer_lib/libxfer_ffi.a"
mv "$OUT_DIR/combined.a" "$OUT_DIR/libmynet_agent.a"
ls -lh "${OUT_DIR}/libmynet_agent.a" "${OUT_DIR}/libmynet_agent.h"
