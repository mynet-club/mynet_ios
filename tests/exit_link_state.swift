// Compile alongside gnb_ios/App/ExitLinkState.swift.
@main
struct ExitLinkTests {
    static func main() {
        func state(_ uptime: Int, running: Bool = true, localOnly: Bool = false,
                   selected: Bool = true, client: Bool? = true, online: Bool = false, received: Bool = false) -> ExitLinkState {
            ExitLinkState.resolve(running: running, localOnly: localOnly, selected: selected,
                                  client: client, online: online, received: received, uptime: uptime)
        }
        precondition(state(5, running: false, online: true) == .disconnected)
        precondition(state(5, localOnly: true) == .localOnly)
        precondition(state(5, selected: false) == .disabled)
        precondition(state(5, client: false, online: true) == .inactive)
        precondition(state(5, client: nil) == .unknown)
        precondition(state(45) == .connecting)
        precondition(state(45, online: true) == .reachable)
        precondition(state(75) == .unconfirmed)
        precondition(state(90, online: true) == .reachable)
        precondition(state(20, received: true) == .receiving)
        precondition(state(20, localOnly: true, received: true) == .localOnly)
        precondition(state(20, client: false, received: true) == .inactive)
        var reception = ExitReception()
        precondition(!reception.sample(peer: "a", bytes: 30, now: 0))
        precondition(reception.sample(peer: "a", bytes: 31, now: 1))
        precondition(!reception.sample(peer: "a", bytes: 31, now: 38))
        precondition(reception.sample(peer: "a", bytes: 32, now: 39))
        precondition(!reception.sample(peer: "a", bytes: 0, now: 40))
        precondition(reception.sample(peer: "a", bytes: 8, now: 41))
        precondition(!reception.sample(peer: "b", bytes: 500, now: 42))
        print("PASS exit link state")
    }
}
