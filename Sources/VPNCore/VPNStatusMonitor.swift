import Foundation

/// Retains the last successful observation and permits only one background probe at a time.
@MainActor
public final class VPNStatusMonitor {
    public private(set) var state: VPNState?
    public private(set) var checkedAt: Date?
    private let clock: () -> Date
    private var checking = false
    private var revision = 0

    public init(clock: @escaping () -> Date = Date.init) {
        self.clock = clock
    }

    /// Failed observations preserve the previous state and its timestamp.
    public func record(_ result: CLIResult) {
        if case .state(let state) = result {
            self.state = state
            checkedAt = clock()
        }
    }

    /// Discards the result of an in-flight probe without clearing the last successful observation.
    public func invalidate() {
        revision += 1
    }

    /// Returns nil when another probe is running or the result was invalidated while awaiting it.
    public func check(using operation: () async -> CLIResult) async -> CLIResult? {
        guard !checking else { return nil }
        checking = true
        let current = revision
        defer { checking = false }
        let result = await operation()
        guard revision == current else { return nil }
        record(result)
        return result
    }
}
