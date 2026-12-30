#!/usr/bin/env bash
# Run on macOS with the same headers and native archive as the iOS build.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [[ -z "${MYNET_GNB_ROOT:-}" ]]; then
    revision=$(cat gnb.revision)
    for tree in ../mynet_gnb_main ../mynet_gnb; do
        if git -C "$tree" cat-file -e "$revision^{commit}" 2>/dev/null; then
            git -C "$tree" archive "$revision" src mynet libs version | tar -xf - -C "$tmp"
            export MYNET_GNB_ROOT="$tmp"
            break
        fi
    done
fi
g=${MYNET_GNB_ROOT:?Missing pinned GNB source}
if [[ -f "$g/src/gnb_lan_ios.h" ]]; then
    cc -std=gnu11 -I"$g/src" tests/lan_ios.c -o "$tmp/lan"
    "$tmp/lan"
fi
make build-lib-host
lib=dist/host-check/libgnb_ios.a
flags=(-Wl,-dead_strip -std=gnu11 -DGNB_IOS_BUILD=1 -Inative -I"$g/src" -I"$g/libs"
       -I"$g/mynet/integration" -I"$g/mynet/proxy" -I"$g/mynet/utc" -I"$g/mynet/probe")
# Isolate the bridge from the real sockets for the stop and packet tests.
ar -p "$lib" native_gnb_ios_bridge.o > "$tmp/bridge.o"
cc "${flags[@]}" tests/index_stop.c "$tmp/bridge.o" -o "$tmp/stop"
"$tmp/stop"
cc "${flags[@]}" tests/exit_selection.c "$lib" -o "$tmp/select"
"$tmp/select"
swiftc gnb_ios/Shared/GnbConfigParser.swift tests/startup_exit.swift -o "$tmp/defaults"
"$tmp/defaults"
swiftc gnb_ios/App/ExitLinkState.swift tests/exit_link_state.swift -o "$tmp/link"
"$tmp/link"
bash tests/packet_flow.sh
for capability in 0 1; do
    extra=()
    if [[ $capability == 1 ]]; then
        extra=(-DMYNET_EMBED_UTCD=1 -I"${MYNET_UTC_ROOT:-../mynet_utc}/include")
    fi
    cc "${flags[@]}" ${extra[@]+"${extra[@]}"} tests/utc_gate.c -o "$tmp/utc"
    "$tmp/utc"
done
