import Foundation

enum GnbIPCCommand: String {
    case status = "STATUS"
    case rebind = "REBIND"
}

struct GnbStatusPayload: Codable {
    let running: Bool
    let uuid: UInt64?
    let ip4: String?
    let peersOnline: UInt64?
    let peersTotal: UInt64?
    let rxBytes: UInt64?
    let txBytes: UInt64?
}
