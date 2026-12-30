#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xfer="${XFER_DIR:-$PWD/../mynet_xfer}"
(cd "$xfer" && "${CARGO:-$HOME/.cargo/bin/cargo}" build --locked --release -p xfer-ffi)
swiftc -O gnb_ios/App/Album{Query,Models,Batch}.swift tests/album_loopback.swift \
  "${CARGO_TARGET_DIR:-$xfer/target}/release/libxfer_ffi.a" -framework Security -liconv -o "$work/bench"
"$work/bench"
