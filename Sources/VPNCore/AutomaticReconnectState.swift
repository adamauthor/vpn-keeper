import Foundation

/// Persists reconnect intent and blocking using the existing preference keys.
public struct AutomaticReconnectState {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var keepConnected: Bool { defaults.bool(forKey: "keepConnected") }
    public var blocked: Bool {
        get { defaults.bool(forKey: "automaticBlocked") }
        nonmutating set { defaults.set(newValue, forKey: "automaticBlocked") }
    }

    /// Resumes automatic reconnect across application restarts.
    public func resume() {
        blocked = false
        defaults.set(true, forKey: "keepConnected")
    }

    /// Allows reconnect only for enabled, unblocked QR/TOTP mode.
    public func canReconnect(mode: OTPMode) -> Bool {
        mode == .automatic && keepConnected && !blocked
    }
}
