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
        var bufSize: Int32 = 512 * 1024
        for fd in fds {
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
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
            self.lock.unlock()

            guard active, fd >= 0 else { return }

            for packet in packets {
                guard !packet.isEmpty else { continue }
                packet.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return }
                    _ = send(fd, base, rawBuf.count, 0)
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

            while true {
                self.lock.lock()
                let active = self.isRunning
                let fd = self.swiftFd
                self.lock.unlock()

                guard active, fd >= 0 else { break }

                let n = recv(fd, &buffer, maxPacketSize, 0)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    break
                }

                let version = buffer[0] >> 4
                let proto: NSNumber = (version == 6) ? NSNumber(value: AF_INET6) : NSNumber(value: AF_INET)
                let data = Data(bytes: buffer, count: n)
                self.packetFlow.writePackets([data], withProtocols: [proto])
            }
        }
    }
}
