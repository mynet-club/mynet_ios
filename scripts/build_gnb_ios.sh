#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-iphoneos}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Standalone CI and local builds consume the same shared source revision.
if [[ -z "${MYNET_GNB_ROOT+x}" ]]; then
  revision=$(cat "$ROOT_DIR/gnb.revision")
  [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || exit 1
  GNB_DIR=""
  for tree in "$ROOT_DIR/../mynet_gnb_main" "$ROOT_DIR/../mynet_gnb"; do
    if git -C "$tree" cat-file -e "$revision^{commit}" 2>/dev/null; then
      GNB_DIR=$(mktemp -d)
      trap 'rm -rf "$GNB_DIR"' EXIT
      git -C "$tree" archive "$revision" src mynet libs version | tar -xf - -C "$GNB_DIR"
      break
    fi
  done
  if [[ -z "$GNB_DIR" ]]; then
    echo "Need shared mynet_gnb commit $revision. Use MYNET_GNB_ROOT for development." >&2
    exit 1
  fi
else
  GNB_DIR="$MYNET_GNB_ROOT"
fi
if [[ -z "$GNB_DIR" || ! -s "$GNB_DIR/mynet/extensions.list" || ! -f "$GNB_DIR/mynet/integration/gnb_probe_hooks.h" ]]; then
  echo "Expected shared GNB 1.7 checkout with Probe hooks" >&2
  exit 1
fi
echo "GNB source: $GNB_DIR (${revision:-development})"
NATIVE_DIR="${ROOT_DIR}/native"

CROSS_MODE=0
case "${MODE}" in
  iphoneos)
    if command -v xcrun >/dev/null 2>&1 && xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
      SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
      CC="$(xcrun --sdk iphoneos --find clang)"
      AR="$(xcrun --sdk iphoneos --find ar)"
      ARCH_FLAGS="-arch arm64 -isysroot ${SDK_PATH} -miphoneos-version-min=15.0"
    else
      # Cross mode (e.g. Linux build host): plain clang with -target arm64-apple-ios
      # and an Apple SDK sysroot (osxcross MacOSX SDK is fine for this pure-POSIX C
      # surface; TARGET_OS_IPHONE is driven by the target triple, not the SDK).
      CROSS_MODE=1
      SDK_PATH="${IOS_SDK_PATH:-/opt/osxcross/SDK/MacOSX26.5.sdk}"
      if [ ! -d "${SDK_PATH}" ]; then
        echo "iOS SDK sysroot not found: ${SDK_PATH} (set IOS_SDK_PATH)" >&2
        exit 1
      fi
      CC="${CC:-clang}"
      if [ -z "${AR:-}" ]; then
        if command -v llvm-ar >/dev/null 2>&1; then
          AR="llvm-ar"
        else
          AR="ar"
        fi
      fi
      ARCH_FLAGS="-target arm64-apple-ios15.0 -isysroot ${SDK_PATH} -Wno-incompatible-sysroot"
    fi
    OUT_DIR="${ROOT_DIR}/dist/ios-arm64"
    OBJ_DIR="${ROOT_DIR}/build/ios-arm64"
    ;;
  iphonesimulator)
    SIM_ARCH="${SIM_ARCH:-$(uname -m)}"
    SDK_PATH="$(xcrun --sdk iphonesimulator --show-sdk-path)"
    CC="$(xcrun --sdk iphonesimulator --find clang)"
    AR="$(xcrun --sdk iphonesimulator --find ar)"
    ARCH_FLAGS="-arch ${SIM_ARCH} -isysroot ${SDK_PATH} -mios-simulator-version-min=15.0"
    OUT_DIR="${ROOT_DIR}/dist/ios-sim-${SIM_ARCH}"
    OBJ_DIR="${ROOT_DIR}/build/ios-sim-${SIM_ARCH}"
    ;;
  host)
    CC="clang"
    AR="ar"
    ARCH_FLAGS=""
    OUT_DIR="${MYNET_HOST_OUT:-${ROOT_DIR}/dist/host-check}"
    OBJ_DIR="${MYNET_HOST_OBJ:-${ROOT_DIR}/build/host-check}"
    ;;
  *)
    echo "Usage: $0 [iphoneos|iphonesimulator|host]" >&2
    exit 1
    ;;
esac

mkdir -p "${OBJ_DIR}" "${OUT_DIR}"

CFLAGS_COMMON=(
  -O2
  -fPIC
  -DGNB_IOS_BUILD=1
  -DNO_GZIP=1
  -I"${GNB_DIR}/src"
  -I"${GNB_DIR}/libs"
  -I"${GNB_DIR}/libs/zlib"
  -I"${NATIVE_DIR}"
)

# Upstream opengnb keeps its historical warning set (unused vars/labels, etc.).
# We do NOT patch upstream sources (patch-purity rule), so silence the noise
# for shared GNB files only; native/ is compiled strictly below.
CFLAGS_UPSTREAM=(
  -Wno-deprecated-non-prototype
  -Wno-unused-variable
  -Wno-unused-but-set-variable
  -Wno-unused-label
  -Wno-unused-function
  -Wno-sometimes-uninitialized
)

CFLAGS_NATIVE=(
  -Wall
  -Wextra
  -Werror
)

# Host tests exercise the incapable path unless explicitly building for iOS.
UTC_LIB=""
if [[ "$MODE" != host && "${MYNET_EMBED_UTCD:-1}" == 1 ]]; then
  UTC_ROOT="${MYNET_UTC_ROOT:-$ROOT_DIR/../mynet_utc}"
  UTC_LIB="$UTC_ROOT/lib/$MODE/libutcd.a"
  [[ -s "$UTC_LIB" ]] || { echo "Missing $UTC_LIB. Run scripts/dev/build-ios-utcd.sh $MODE in mynet_utc." >&2; exit 1; }
  CFLAGS_NATIVE+=(-DMYNET_EMBED_UTCD=1 -I"$UTC_ROOT/include")
fi

SOURCES=(
  # Vendored zlib
  "${GNB_DIR}/libs/zlib/adler32.c"
  "${GNB_DIR}/libs/zlib/deflate.c"
  "${GNB_DIR}/libs/zlib/inffast.c"
  "${GNB_DIR}/libs/zlib/inflate.c"
  "${GNB_DIR}/libs/zlib/inftrees.c"
  "${GNB_DIR}/libs/zlib/trees.c"
  "${GNB_DIR}/libs/zlib/zutil.c"

  # Vendored ed25519 + hash
  "${GNB_DIR}/libs/ed25519/add_scalar.c"
  "${GNB_DIR}/libs/ed25519/fe.c"
  "${GNB_DIR}/libs/ed25519/ge.c"
  "${GNB_DIR}/libs/ed25519/key_exchange.c"
  "${GNB_DIR}/libs/ed25519/keypair.c"
  "${GNB_DIR}/libs/ed25519/sc.c"
  "${GNB_DIR}/libs/ed25519/seed.c"
  "${GNB_DIR}/libs/ed25519/sha512.c"
  "${GNB_DIR}/libs/ed25519/sign.c"
  "${GNB_DIR}/libs/ed25519/verify.c"
  "${GNB_DIR}/libs/hash/murmurhash.c"

  # GNB crypto
  "${GNB_DIR}/src/gnb_binary.c"
  "${GNB_DIR}/src/crypto/arc4/arc4.c"
  "${GNB_DIR}/src/crypto/xor/xor.c"
  "${GNB_DIR}/src/crypto/random/gnb_random.c"

  # GNB core (excluding cli/gnb.c, gnb_daemon.c, gnb_drv_darwin.c, unix_platform.c fork)
  "${GNB_DIR}/src/gnb_argv.c"
  "${GNB_DIR}/src/gnb_core.c"
  "${GNB_DIR}/src/gnb_worker.c"
  "${GNB_DIR}/src/gnb_ctl_block.c"
  "${GNB_DIR}/src/gnb_address.c"
  "${GNB_DIR}/src/gnb_primary_worker.c"
  "${GNB_DIR}/src/gnb_pf_worker.c"
  "${GNB_DIR}/src/gnb_node_worker.c"
  "${GNB_DIR}/src/gnb_index_worker.c"
  "${GNB_DIR}/src/gnb_index_service_worker.c"
  "${GNB_DIR}/src/gnb_secure_index_worker.c"
  "${GNB_DIR}/src/gnb_secure_index_service_worker.c"
  "${GNB_DIR}/src/gnb_detect_worker.c"
  "${GNB_DIR}/src/gnb_conf.c"
  "${GNB_DIR}/src/gnb_conf_file.c"
  "${GNB_DIR}/src/gnb_config_lite.c"
  "${GNB_DIR}/src/gnb_node.c"
  "${GNB_DIR}/src/gnb_udp.c"
  "${GNB_DIR}/src/gnb_payload16.c"
  "${GNB_DIR}/src/gnb_ring_buffer_fixed.c"
  "${GNB_DIR}/src/gnb_time.c"
  "${GNB_DIR}/src/gnb_lru32.c"
  "${GNB_DIR}/src/gnb_fixed_pool.c"
  "${GNB_DIR}/src/gnb_doubly_linked_list.c"
  "${GNB_DIR}/src/gnb_alloc.c"
  "${GNB_DIR}/src/gnb_mmap.c"
  "${GNB_DIR}/src/gnb_realpath.c"
  "${GNB_DIR}/src/gnb_arg_list.c"
  "${GNB_DIR}/src/gnb_log.c"
  "${GNB_DIR}/src/gnb_hash32.c"
  "${GNB_DIR}/src/gnb_keys.c"
  "${GNB_DIR}/src/gnb_nodeid.c"
  "${GNB_DIR}/src/gnb_mod_register.c"

  # Packet filters
  "${GNB_DIR}/src/gnb_pf.c"
  "${GNB_DIR}/src/gnb_unified_forwarding.c"
  "${GNB_DIR}/src/packet_filter/gnb_pf_route.c"
  "${GNB_DIR}/src/packet_filter/gnb_pf_crypto_xor.c"
  "${GNB_DIR}/src/packet_filter/gnb_pf_crypto_arc4.c"
  "${GNB_DIR}/src/packet_filter/gnb_pf_zip.c"
  "${GNB_DIR}/src/packet_filter/gnb_pf_dump.c"

  # iOS driver & bridge
  "${ROOT_DIR}/../mynet_agent/shared/mobilegnb/endpoint.c"
  "${NATIVE_DIR}/gnb_drv_ios.c"
  "${NATIVE_DIR}/mynet_ios_dns.c"
  "${NATIVE_DIR}/gnb_ios_bridge.c"
)

CORE_FLAGS=("${CFLAGS_UPSTREAM[@]}")
CFLAGS_COMMON+=(-I"$GNB_DIR/mynet/integration" -I"$GNB_DIR/mynet/proxy" -I"$GNB_DIR/mynet/utc" -I"$GNB_DIR/mynet/probe")
while IFS= read -r file || [[ -n "$file" ]]; do
  [[ -n "$file" ]] && SOURCES+=("$GNB_DIR/$file")
done < "$GNB_DIR/mynet/extensions.list"
# Only the core selects the Apple driver. Leave the desktop build untouched.
CORE_FLAGS+=(-Dgnb_tun_drv_darwin=gnb_tun_drv_ios)

OBJS=()
if [ "${CROSS_MODE}" = "1" ]; then MODE_TAG="${MODE} cross"; else MODE_TAG="${MODE}"; fi
echo "==> Building libgnb_ios.a (${MODE_TAG}, CC=${CC}, AR=${AR})..."
for src in "${SOURCES[@]}"; do
  base="$(basename "${src}" .c)"
  parent="$(basename "$(dirname "${src}")")"
  obj="${OBJ_DIR}/${parent}_${base}.o"
  case "${src}" in
    "${NATIVE_DIR}"/*) EXTRA_CFLAGS=("${CFLAGS_NATIVE[@]}") ;;
    */mobilegnb/endpoint.c) EXTRA_CFLAGS=("${CFLAGS_NATIVE[@]}") ;;
    */gnb_primary_worker.c|*/gnb_pf_worker.c)
      # Bind the mobile host's endpoint filters at the worker boundary.
      EXTRA_CFLAGS=("${CFLAGS_UPSTREAM[@]}" -Dgnb_pf_core_conf=mynet_mobile_pf_configure -Dgnb_pf_inet=mynet_mobile_pf_receive)
      ;;
    */gnb_core.c) EXTRA_CFLAGS=("${CORE_FLAGS[@]}") ;;
    */gnb_index_worker.c|*/gnb_secure_index_worker.c)
      # The extension cannot drain an entire paced discovery batch at stop.
      EXTRA_CFLAGS=("${CFLAGS_UPSTREAM[@]}" -Dgnb_send_to_address_through_all_sockets=mynet_mobile_index_send -Dgnb_send_detect_probe=mynet_mobile_detect_send)
      if [[ "$src" == */gnb_index_worker.c ]]; then
        EXTRA_CFLAGS+=(-Dgnb_send_address_list_through_all_sockets=mynet_mobile_index_list_send)
      fi
      ;;
    *)                EXTRA_CFLAGS=("${CFLAGS_UPSTREAM[@]}") ;;
  esac
  "${CC}" ${ARCH_FLAGS} "${CFLAGS_COMMON[@]}" "${EXTRA_CFLAGS[@]}" -c "${src}" -o "${obj}"
  OBJS+=("${obj}")
done

LIB_PATH="${OUT_DIR}/libgnb_ios.a"
rm -f "${LIB_PATH}"
"${AR}" rcs "${LIB_PATH}" "${OBJS[@]}"
if [[ -n "$UTC_LIB" ]]; then
  xcrun libtool -static -o "$LIB_PATH.tmp" "$LIB_PATH" "$UTC_LIB"
  mv "$LIB_PATH.tmp" "$LIB_PATH"
fi
cp "${NATIVE_DIR}/gnb_ios_bridge.h" "${OUT_DIR}/"

echo "==> Built: ${LIB_PATH} ($(wc -c < "${LIB_PATH}" | tr -d ' ') bytes)"
