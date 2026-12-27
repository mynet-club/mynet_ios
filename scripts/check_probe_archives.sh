#!/bin/sh
# Native archives can outlive a branch change. Check before linking both targets.
set -eu
export LC_ALL=C
dir=${1:?native archive directory required}
require_marker() {
    if ! grep -aFq "$2" "$dir/$1"; then
        echo "error: missing $2 in $dir/$1. Rebuild both iOS native libraries for the selected SDK." >&2
        exit 1
    fi
}
require_marker libmynet_agent.a X-MyNet-Probe-Policy
require_marker libmynet_agent.a probe.need
require_marker libmynet_agent.a _MynetAgentNetworkRebound
require_marker libgnb_ios.a probe.enabled
require_marker libgnb_ios.a _gnb_ext_probe_ticket
require_marker libmynet_agent.a _MynetUTCPrepareV2
require_marker libmynet_agent.a _MynetUTCTickV2
require_marker libmynet_agent.a _MynetUTCStopV2
require_marker libgnb_ios.a _gnb_ios_utc_healthy
if [ "${MYNET_EMBED_UTCD:-1}" = 1 ]; then
    require_marker libgnb_ios.a _mn_utcd_start
    require_marker libgnb_ios.a _mn_utcd_stop
fi
