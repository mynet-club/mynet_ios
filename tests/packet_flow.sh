#!/bin/bash
# macOS harness for the production socket bridge without a VPN entitlement.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^import NetworkExtension/d' gnb_ios/PacketTunnel/PacketFlowBridge.swift > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'

final class NEPacketTunnelFlow {
    let delivered = DispatchSemaphore(value: 0)
    var count = 0
    var calls = 0

    func readPackets(_ completion: ([Data], [NSNumber]) -> Void) {}

    func writePackets(_ data: [Data], withProtocols protocols: [NSNumber]) -> Bool {
        precondition(!data.isEmpty && data.count == protocols.count && data.count <= 32)
        calls += 1
        for (i, packet) in data.enumerated() {
            precondition(packet.count == 1400)
            precondition(Int(packet[1]) * 256 + Int(packet[2]) == count)
            precondition(protocols[i].int32Value == (count % 2 == 0 ? AF_INET : AF_INET6))
            count += 1
            if count == 1 || count == 4097 { delivered.signal() }
        }
        return true
    }
}

let flow = NEPacketTunnelFlow()
let bridge = PacketFlowBridge(packetFlow: flow)
let fd = try bridge.start()
var packet = [UInt8](repeating: 0, count: 1400)
for i in 0...4096 {
    packet[0] = i % 2 == 0 ? 0x45 : 0x60
    packet[1] = UInt8(i / 256)
    packet[2] = UInt8(i % 256)
    while send(fd, &packet, packet.count, 0) < 0 {
        precondition(errno == ENOBUFS || errno == EINTR)
        usleep(50)
    }
    // A lone packet must reach the flow before the burst is sent.
    if i == 0 || i == 4096 {
        precondition(flow.delivered.wait(timeout: .now() + 2) == .success)
    }
}
print("Delivered", flow.count, "packets in", flow.calls, "calls")
bridge.stopSwiftEnd()
bridge.closeGnbEnd()
SWIFT
xcrun swiftc -O "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"
