import Foundation
import NetworkExtension
import Darwin

/// Bridges NEPacketTunnelFlow <-> gnb_drv_ios via a SOCK_DGRAM AF_UNIX socketpair.
/// Raw L3 IP packets flow on both sides with no 4-byte Darwin utun PI header.
final class PacketFlowBridge {
    private let packetFlow: NEPacketTunnelFlow
    private var swiftFd: Int32 = -1
    private var gnbFd: Int32 = -1
    private var isRunning = false
    private let lock = NSLock()
    private var progress = TunnelProgress()

    func snapshot() -> TunnelProgress {
        lock.lock()
        defer { lock.unlock() }
        return progress
    }
    private let outboundQueue = DispatchQueue(label: "club.mynet.gnb.tunnel.outbound", qos: .userInitiated)

    init(packetFlow: NEPacketTunnelFlow) {
        self.packetFlow = packetFlow
    }

    /// Creates the SOCK_DGRAM socketpair and returns the fd to hand to gnb_ios_start().
    func start() throws -> Int32 {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // Increase socket buffers to absorb bursty VPN traffic without drops.
        let targets: [Int32] = [512 * 1024, 256 * 1024]
        for fd in fds {
            for opt in [SO_SNDBUF, SO_RCVBUF] {
                for target in targets {
                    var bufSize = target
                    if setsockopt(fd, SOL_SOCKET, opt, &bufSize, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                        break
                    }
                }
            }
        }

        lock.lock()
        swiftFd = fds[0]
        gnbFd = fds[1]
        isRunning = true
        lock.unlock()

        startReadingFromPacketFlow()
        startReadingFromGnb()
        return fds[1]
    }

    /// Closes the Swift end first so gnb_primary_worker's select() wakes up with EOF,
    /// then closes the GNB end after gnb_ios_stop() has detached from it.
    func stopSwiftEnd() {
        lock.lock()
        isRunning = false
        let fd = swiftFd
        swiftFd = -1
        lock.unlock()

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    func closeGnbEnd() {
        lock.lock()
        let fd = gnbFd
        gnbFd = -1
        lock.unlock()

        if fd >= 0 {
            close(fd)
        }
    }

    // MARK: - TUN (iOS) -> GNB
    private func startReadingFromPacketFlow() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            self.lock.lock()
            let active = self.isRunning
            let fd = self.swiftFd
            if active { self.progress.sent(packets) }
            self.lock.unlock()

            guard active, fd >= 0 else { return }

            // The core temporarily stops draining this socket during rebind.
            // Never block the NetworkExtension callback on a full queue.
            var retries = 0
            for packet in packets {
                guard !packet.isEmpty else { continue }
                packet.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    while send(fd, base, rawBuf.count, MSG_DONTWAIT) < 0 {
                        if errno == EINTR && retries < 6 {
                            retries += 1
                            continue
                        }
                        if (errno == ENOBUFS || errno == EAGAIN) && retries < 6 {
                            retries += 1
                            usleep(200)
                            continue
                        }
                        break
                    }
                }
            }
            self.startReadingFromPacketFlow()
        }
    }

    // MARK: - GNB -> TUN (iOS)
    private func startReadingFromGnb() {
        outboundQueue.async { [weak self] in
            guard let self else { return }
            let maxPacketSize = 8192
            var buffer = [UInt8](repeating: 0, count: maxPacketSize)

            let limit = 32
            let ipv4 = NSNumber(value: AF_INET)
            let ipv6 = NSNumber(value: AF_INET6)
            var packets = [Data]()
            var protocols = [NSNumber]()
            packets.reserveCapacity(limit)
            protocols.reserveCapacity(limit)

            while true {
                self.lock.lock()
                let active = self.isRunning
                let fd = self.swiftFd
                self.lock.unlock()

                guard active, fd >= 0 else { break }

                // Block only for the first packet, then drain an existing burst.
                packets.removeAll(keepingCapacity: true)
                protocols.removeAll(keepingCapacity: true)
                var finished = false
                while packets.count < limit {
                    let flags: Int32 = packets.isEmpty ? 0 : MSG_DONTWAIT
                    let n = recv(fd, &buffer, maxPacketSize, flags)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 {
                        finished = !(n < 0 && errno == EAGAIN)
                        break
                    }
                    packets.append(Data(bytes: buffer, count: n))
                    protocols.append(buffer[0] >> 4 == 6 ? ipv6 : ipv4)
                }
                if !packets.isEmpty {
                    // This queue runs one long-lived work item. Release the
                    // Objective-C bridges to NSArray/NSData after each batch.
                    autoreleasepool {
                        if self.packetFlow.writePackets(packets, withProtocols: protocols) {
                            self.lock.lock()
                            self.progress.received(packets)
                            self.lock.unlock()
                        }
                    }
                }
                if finished { break }
            }
        }
    }
}

// Count batches, not bytes. A peer's in_bytes can grow on our own sends.
struct TunnelProgress {
    var requests: UInt64 = 0
    var deliveries: UInt64 = 0

    fileprivate var destination: UInt32?

    private var lastRequest: TimeInterval = 0

    func waitingForReply(at now: TimeInterval) -> Bool {
        requests >= 3 && now - lastRequest <= 4
    }

    mutating func sent(_ packets: [Data], now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let packet = packets.first(where: Self.expectsReply) else { return }
        let target = packet.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self) }
        if destination != target || now - lastRequest > 4 {
            destination = target
            requests = 0
        }
        lastRequest = now
        requests &+= 1
    }

    mutating func received(_ packets: [Data]) {
        guard let destination, packets.contains(where: { packet in
            packet.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                p.count >= 20 && p[0] >> 4 == 4 &&
                    p.loadUnaligned(fromByteOffset: 12, as: UInt32.self) == destination
            }
        }) else { return }
        requests = 0
        deliveries &+= 1
    }

    static func expectsReply(_ packet: Data) -> Bool {
        packet.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            guard p.count >= 20, p[0] >> 4 == 4, p[6] & 0x1f == 0, p[7] == 0 else { return false }
            let offset = Int(p[0] & 15) * 4
            guard offset >= 20, p.count >= offset + 8 else { return false }
            if p[9] == IPPROTO_ICMP { return p[offset] == 8 }
            return p[9] == IPPROTO_TCP && p.count >= offset + 20 && p[offset + 13] & 0x12 == 2
        }
    }
}

// Only one additional socket refresh per physical transition. Require
// sustained unanswered requests so idle tunnels and UDP uploads stay up.
struct CellularRecovery {
    private let deadline: TimeInterval
    private var previous: TunnelProgress
    private var firstUnanswered: TimeInterval?

    init(now: TimeInterval, progress: TunnelProgress) {
        deadline = now + 40
        previous = progress
    }

    mutating func sample(now: TimeInterval, progress: TunnelProgress) -> Bool {
        defer { previous = progress }
        guard now <= deadline else { return false }
        if progress.deliveries != previous.deliveries || progress.destination != previous.destination || progress.requests <= previous.requests {
            firstUnanswered = nil
            return false
        }
        guard let start = firstUnanswered else {
            firstUnanswered = now
            return false
        }
        return now - start >= 5
    }
}

struct CellularLease {
    var address: UInt32?

    mutating func changed(to next: UInt32?) -> Bool {
        guard let next, next != 0 else { return false }
        defer { address = next }
        return address != nil && address != next
    }
}
