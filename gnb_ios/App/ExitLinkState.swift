// A saved exit is a preference. Only the live tunnel can confirm client mode.
// A measured path describes reachability, not end-to-end Internet service.
enum ExitLinkState: Equatable {
    case disconnected, localOnly, disabled, inactive, unknown, connecting, unconfirmed, receiving, reachable

    static func resolve(running: Bool, localOnly: Bool, selected: Bool, client: Bool?,
                        online: Bool, received: Bool, uptime: Int) -> Self {
        guard running else { return .disconnected }
        guard !localOnly else { return .localOnly }
        guard selected else { return .disabled }
        guard let client else { return .unknown }
        guard client else { return .inactive }
        if online { return .reachable }
        if received { return .receiving }
        // One measured-path lifetime. Missing PONG is not evidence of a node outage.
        return uptime < 75 ? .connecting : .unconfirmed
    }
}

// Only count new bytes delivered by this peer during the current session.
// A nonzero cumulative counter at app launch may describe old traffic.
struct ExitReception {
    private var peer = ""
    private var bytes: UInt64 = 0
    private var receivedAt: Double?

    mutating func sample(peer id: String, bytes current: UInt64, now: Double) -> Bool {
        defer { peer = id; bytes = current }
        if id != peer || current < bytes {
            receivedAt = nil
        } else if current > bytes {
            receivedAt = now
        }
        guard let receivedAt else { return false }
        return (0..<37).contains(now - receivedAt)
    }
}
