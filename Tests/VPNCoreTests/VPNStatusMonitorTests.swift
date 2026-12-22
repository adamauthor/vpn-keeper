import Foundation
import Testing

@testable import VPNCore

@MainActor
struct VPNStatusMonitorTests {
    @Test func failedProbePreservesLastSuccessfulObservation() async {
        var now = Date(timeIntervalSince1970: 1000)
        let monitor = VPNStatusMonitor(clock: { now })
        checkEqual(await monitor.check { .state(.connecting) }, .state(.connecting))
        checkEqual(monitor.state, .connecting)
        checkEqual(monitor.checkedAt, now)
        now = now.addingTimeInterval(5)
        checkEqual(await monitor.check { .failed(.service) }, .failed(.service))
        checkEqual(monitor.state, .connecting)
        checkEqual(monitor.checkedAt, Date(timeIntervalSince1970: 1000))
        now = now.addingTimeInterval(5)
        checkEqual(await monitor.check { .state(.connected) }, .state(.connected))
        checkEqual(monitor.state, .connected)
        checkEqual(monitor.checkedAt, now)
    }

    @Test func overlappingProbeIsSkippedAndCancelledResultCannotOverwriteNewObservation() async {
        var now = Date(timeIntervalSince1970: 1000)
        let monitor = VPNStatusMonitor(clock: { now })
        let started = AsyncStream<Void>.makeStream()
        var gate: CheckedContinuation<CLIResult, Never>?
        let task = Task {
            await monitor.check {
                await withCheckedContinuation { continuation in
                    gate = continuation
                    started.continuation.yield(())
                }
            }
        }
        for await _ in started.stream { break }
        var overlappingRan = false
        let overlapping = await monitor.check {
            overlappingRan = true
            return .state(.disconnected)
        }
        checkNil(overlapping)
        checkFalse(overlappingRan)
        monitor.invalidate()
        now = now.addingTimeInterval(5)
        monitor.record(.state(.connected))
        gate?.resume(returning: .state(.disconnected))
        checkNil(await task.value)
        checkEqual(monitor.state, .connected)
        checkEqual(monitor.checkedAt, now)
        now = now.addingTimeInterval(5)
        checkEqual(await monitor.check { .state(.disconnected) }, .state(.disconnected))
        checkEqual(monitor.state, .disconnected)
        checkEqual(monitor.checkedAt, now)
        started.continuation.finish()
    }
}
