#!/bin/bash
# Run host checks. Optionally pass a built arm64 simulator .app and an iOS runtime identifier.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
id=
cleanup() {
  if [[ -n "$id" ]]; then
    xcrun simctl shutdown "$id" || true
    xcrun simctl delete "$id"
  fi
  rm -rf "$work"
}
trap cleanup EXIT
swiftc -O gnb_ios/App/Album{Query,Models,Batch}.swift tests/album_batch.swift -o "$work/batch"
"$work/batch"
swiftc gnb_ios/App/AlbumQuery.swift tests/album_query.swift -o "$work/query"
"$work/query"
swiftc -O gnb_ios/App/Album{Query,Models,Store}.swift tests/album_store.swift -o "$work/store"
"$work/store"
if [[ $# == 0 ]]; then exit 0; fi
app=$1
runtime=${2:?specify iOS simulator runtime}
mkdir "$work/Tests"
cp tests/AlbumUITests.m "$work/Tests/"
cat >"$work/project.yml" <<'YAML'
name: TransferCheck
targets:
  TransferCheckUITests:
    type: bundle.ui-testing
    platform: iOS
    deploymentTarget: "26.0"
    sources: [Tests]
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: club.mynet.albumuitest
        CODE_SIGN_STYLE: Automatic
        GENERATE_INFOPLIST_FILE: YES
schemes:
  TransferCheck:
    build:
      targets:
        TransferCheckUITests: [test]
    test:
      targets: [TransferCheckUITests]
YAML
id=$(xcrun simctl create "Album-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-13 "$runtime")
xcrun simctl bootstatus "$id" -b
xcrun simctl install "$id" "$app"
cd "$work"
python3 - <<'PY'
import struct, zlib
def chunk(k, data):
    return struct.pack(">I",len(data))+k+data+struct.pack(">I",zlib.crc32(k+data))
for i in range(2):
    raw=(b'\0'+bytes([255,i*128,0])*96)*96
    with open(str(i)+'.png','wb') as f:
        f.write(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',96,96,8,2,0,0,0))
                +chunk(b'IDAT',zlib.compress(raw))+chunk(b'IEND',b''))
PY
ffmpeg -loglevel error -f lavfi -i testsrc2=size=1280x720:rate=30 -t 8 -c:v libx264 -preset ultrafast -pix_fmt yuv420p sample.mov
xcrun simctl addmedia "$id" 0.png 1.png sample.mov
xcodegen generate
check_ui() {
  xcrun simctl privacy "$id" "$1" photos club.mynet.gnb
  xcodebuild test -scheme TransferCheck -destination "platform=iOS Simulator,id=$id" \
    -derivedDataPath "$work/dd" -parallel-testing-enabled NO -collect-test-diagnostics never | tee test.log
  grep -F "ALBUM_$2" test.log
}
check_ui reset PERMISSION_UNREQUESTED
check_ui revoke PERMISSION_DENIED
check_ui grant OFFLINE_PREVIEW_OK
