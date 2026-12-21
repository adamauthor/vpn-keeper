import Testing

@testable import VPNCore

struct ProbePolicyTests {
    @Test func testConnectedTunnelIsCheckedRarely() {
        checkTrue(ProbePolicy.interval(after: .connected) >= 120)
    }

    @Test func testOtherStatesAreCheckedOften() {
        for state: VPNState? in [.disconnected, .connecting, .reconnecting, .unknown, nil] {
            checkTrue(ProbePolicy.interval(after: state) <= 15)
        }
    }
}
