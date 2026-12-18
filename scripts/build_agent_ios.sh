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

mkdir -p "${OUT_DIR}"
cd "${AGENT_DIR}"
export CGO_ENABLED=1
export GOOS=ios
export GOARCH="${GOARCH_TARGET}"
export CC="${CC_BIN}"
export CGO_CFLAGS="${ARCH_FLAGS} -isysroot ${SDK_PATH}"
export CGO_LDFLAGS="${ARCH_FLAGS} -isysroot ${SDK_PATH}"

echo "==> Building libmynet_agent.a (${MODE}/${GOARCH_TARGET})..."
"${GO_BIN}" build -buildmode=c-archive -o "${OUT_DIR}/libmynet_agent.a" .
ls -lh "${OUT_DIR}/libmynet_agent.a" "${OUT_DIR}/libmynet_agent.h"
