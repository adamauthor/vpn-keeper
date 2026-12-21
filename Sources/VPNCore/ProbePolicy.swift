import Foundation

/// How long to wait before asking the Cisco CLI for the tunnel state again.
///
/// Every `vpn state` call starts a short-lived Cisco process that opens a WindowServer connection. Polling every
/// 15 seconds left thousands of such connections a day, and WindowServer froze the UI while discarding them.
/// A connected tunnel is therefore checked rarely; network changes, wake and unlock still trigger an immediate check.
public enum ProbePolicy {
    public static let connected: TimeInterval = 120
    public static let transitional: TimeInterval = 15

    public static func interval(after state: VPNState?) -> TimeInterval {
        state == .connected ? connected : transitional
    }
}
