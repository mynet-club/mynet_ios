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

    var callback: (([Data], [NSNumber]) -> Void)?
    func readPackets(_ completion: @escaping ([Data], [NSNumber]) -> Void) {
        callback = completion
    }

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
// During rebind nobody drains the native end. The callback must still
// finish, even if the batch exceeds the entire datagram queue.
let returned = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
    flow.callback?(Array(repeating: Data(repeating: 0, count: 1400), count: 2048), [])
    returned.signal()
}
precondition(returned.wait(timeout: .now() + 2) == .success)
print("PASS bounded writes during rebind")
bridge.stopSwiftEnd()
bridge.closeGnbEnd()
SWIFT
xcrun swiftc -O "$tmp/main.swift" -o "$tmp/check"
"$tmp/check"

# Exercise the same progress sampler the PacketTunnel uses after a handoff.
sed '/^import NetworkExtension/d' gnb_ios/PacketTunnel/PacketFlowBridge.swift | sed -n '1,2p;/^struct TunnelProgress/,$p' > "$tmp/main.swift"
cat >> "$tmp/main.swift" <<'SWIFT'
var syn = Data(repeating: 0, count: 40)
syn[0] = 0x45
syn[9] = 6
syn[33] = 2
precondition(TunnelProgress.expectsReply(syn))
syn[33] = 0x12
precondition(!TunnelProgress.expectsReply(syn))
syn[9] = 17
precondition(!TunnelProgress.expectsReply(syn))
syn[9] = 1
syn[20] = 8
precondition(TunnelProgress.expectsReply(syn))
syn[7] = 1
precondition(!TunnelProgress.expectsReply(syn))
precondition(!TunnelProgress.expectsReply(Data()))

var tracked = TunnelProgress()
syn[7] = 0
syn[19] = 5
tracked.sent([syn])
tracked.sent([syn])
var reply = syn
reply[20] = 0
reply[15] = 4
tracked.received([Data(), reply])
precondition(tracked.requests == 2 && tracked.deliveries == 0)
syn[19] = 6
tracked.sent([syn])
reply[15] = 5
tracked.received([reply])
precondition(tracked.requests == 1 && tracked.deliveries == 0)
reply[15] = 6
tracked.received([reply])
precondition(tracked.deliveries == 1)
var recent = TunnelProgress()
for i in 1...3 { recent.sent([syn], now: Double(i)) }
precondition(recent.waitingForReply(at: 4))
precondition(!recent.waitingForReply(at: 8))
recent.received([reply])
precondition(!recent.waitingForReply(at: 4))
var progress = TunnelProgress()
var watch = CellularRecovery(now: 0, progress: progress)
func sample(_ seconds: Double, send: Bool = true, receive: Bool = false) -> Bool {
    if send { progress.requests += 1 }
    if receive { progress.deliveries += 1 }
    return watch.sample(now: seconds, progress: progress)
}
precondition(!sample(2, receive: true))
precondition(!sample(4))
precondition(!sample(6))
precondition(!sample(8, send: false))
precondition(!sample(10))
precondition(!sample(12))
precondition(!sample(14, receive: true))
precondition(!sample(16))
precondition(!sample(18))
precondition(!sample(20))
precondition(sample(22))
precondition(!sample(42))
var lease = CellularLease()
precondition(!lease.changed(to: 10))
precondition(!lease.changed(to: nil))
precondition(!lease.changed(to: 0))
precondition(lease.changed(to: 11))
precondition(!lease.changed(to: 11))
print("Cellular recovery tests passed")
SWIFT
xcrun swiftc "$tmp/main.swift" -o "$tmp/recovery"
"$tmp/recovery"
