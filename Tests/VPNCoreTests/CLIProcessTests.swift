import Darwin
import Foundation
import Testing

@testable import VPNCore

struct CLIProcessTests {
    private func fixture(_ script: String) throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("fake-vpn")
        try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return (directory, url)
    }

    @Test func testFullStreamingLoginWithRealChildProcess() async throws {
        let (directory, url) = try fixture(
            """
            [ "$1" = '-s' ] && [ "$2" = 'connect' ] || exit 7
            printf '1) Guests\n2) Staff\nGroup: '
            IFS= read -r answer
            [ "$answer" = '2' ] || exit 8
            printf 'Username: '
            IFS= read -r answer
            [ "$answer" = 'alice' ] || exit 9
            printf 'Password: '
            IFS= read -r answer
            case "$answer" in *[!0-9]*|'') exit 10;; esac
            [ "${#answer}" = '6' ] || exit 11
            printf 'Second Password: '
            IFS= read -r answer
            [ "$answer" = 'test!$`password' ] || exit 12
            printf '\n >> state: Connected\n'
            """)
        defer { try? FileManager.default.removeItem(at: directory) }
        var p = VPNProfile()
        p.server = "https://vpn.example.com"
        p.group = "Staff"
        p.username = "alice"
        let vault = VaultEntry(
            password: "test!$`password", token: try TOTPToken.parse("otpauth://totp/test?secret=JBSWY3DPEHPK3PXP"))
        let result = await CLIProcess(executable: url, request: .connect(p, vault)).run()
        checkEqual(result, .state(.connected))
    }

    @Test func testManualOTPThroughStdinAndExplicitDisconnect() async throws {
        let (directory, url) = try fixture(
            """
            if [ "$1" = 'disconnect' ]; then exit 0; fi
            [ "$#" = '3' ] && [ "$1" = '-s' ] && [ "$2" = 'connect' ] || exit 7
            printf 'Password: '
            IFS= read -r answer
            [ "$answer" = '123456' ] || exit 8
            printf 'Second Password: '
            IFS= read -r answer
            [ "$answer" = 'synthetic-password' ] || exit 9
            printf '\n >> state: Connected\n'
            """)
        defer { try? FileManager.default.removeItem(at: directory) }
        var p = VPNProfile()
        p.server = "https://vpn.example.com"
        p.username = "alice"
        let vault = VaultEntry(password: "synthetic-password")
        let operation = CLIProcess(executable: url, request: .connect(p, vault), manualOTP: "123456")
        let result = await operation.run()
        checkEqual(result, .state(.connected))
        checkTrue(await operation.mayHaveSentOTP)
        checkEqual(await CLIProcess(executable: url, request: .disconnect).run(), .state(.disconnected))
        checkEqual(await CLIProcess(executable: url, request: .connect(p, vault)).run(), .failed(.unsupported))
    }

    @Test @MainActor func testStatusProbeCompletesWhileLoginWaitsForCisco() async throws {
        let (directory, url) = try fixture(
            """
            if [ "$1" = 'state' ]; then
                printf ' >> state: Connecting\n'
                exit 0
            fi
            printf 'Password: '
            IFS= read -r answer
            printf 'Second Password: '
            IFS= read -r answer
            IFS= read -r unused
            """)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = VPNProfile()
        profile.server = "https://vpn.example.com"
        profile.username = "alice"
        let started = AsyncStream<Void>.makeStream()
        let login = CLIProcess(
            executable: url, request: .connect(profile, VaultEntry(password: "synthetic-password")),
            onPhase: { phase in
                if phase == .sentPassword { started.continuation.yield(()) }
            }, manualOTP: "123456")
        let loginTask = Task { await login.run() }
        for await _ in started.stream { break }
        let monitor = VPNStatusMonitor()
        let result = await monitor.check {
            await CLIProcess(executable: url, request: .state).run()
        }
        checkEqual(result, .state(.connecting))
        checkEqual(monitor.state, .connecting)
        checkTrue(monitor.checkedAt != nil)
        login.cancel()
        checkEqual(await loginTask.value, .failed(.cancelled))
        started.continuation.finish()
    }

    @Test func testCyrillicCharacterSplitBetweenReads() async throws {
        // \320\236 is "О"; its two bytes arrive in separate reads.
        let (directory, url) = try fixture(
            "printf '  >> state: \\320'; /bin/sleep 0.2; printf '\\236тключено\\n'")
        defer { try? FileManager.default.removeItem(at: directory) }
        checkEqual(await CLIProcess(executable: url, request: .state).run(), .state(.disconnected))
    }

    @Test func testUnrecognizedStateIsNotReportedAsServiceFailure() async throws {
        let (directory, url) = try fixture("printf '  >> state: Something new\\n'")
        defer { try? FileManager.default.removeItem(at: directory) }
        checkEqual(await CLIProcess(executable: url, request: .state).run(), .failed(.unrecognized))
    }

    @Test func testFailedAuthenticationIsNotAConnection() async throws {
        let (directory, url) = try fixture("printf 'Login failed.\n'; exit 0")
        defer { try? FileManager.default.removeItem(at: directory) }
        let result = await CLIProcess(executable: url, request: .state).run()
        checkEqual(result, .failed(.authentication))
    }

    @Test func testEchoedPasswordIsRemovedBeforeErrorParsing() async throws {
        let (directory, url) = try fixture(
            """
            printf '** unable to get tty! (using stdin), password will echo **\nPassword: '
            IFS= read -r answer
            printf '%s\nSecond Password: ' "$answer"
            IFS= read -r answer
            # Split the echo to exercise buffering, including a secret resembling an error.
            printf '%s' 'Authentication '
            /bin/sleep 0.05
            printf '%s\n >> state: Connected\n' 'failed?'
            """)
        defer { try? FileManager.default.removeItem(at: directory) }
        var p = VPNProfile()
        p.server = "https://vpn.example.com"
        p.username = "alice"
        let vault = VaultEntry(
            password: "Authentication failed?",
            token: try TOTPToken.parse("otpauth://totp/test?secret=JBSWY3DPEHPK3PXP"))
        let result = await CLIProcess(executable: url, request: .connect(p, vault)).run()
        checkEqual(result, .state(.connected))
    }

    @Test func testClientBusyBeforePromptsDoesNotMarkOTPAsSent() async throws {
        let (directory, url) = try fixture(
            "printf 'Connect capability is unavailable. Another Cisco Secure Client application acquired it.\n'")
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = VPNProfile()
        profile.server = "https://vpn.example.com"
        profile.username = "alice"
        let operation = CLIProcess(
            executable: url, request: .connect(profile, VaultEntry(password: "synthetic-password")), manualOTP: "123456"
        )
        checkEqual(await operation.run(), .failed(.clientBusy))
        checkFalse(await operation.mayHaveSentOTP)
    }

    @Test func testCancellationWaitsForTermIgnoringChildBeforeDisconnect() async throws {
        let (directory, url) = try fixture(
            """
            if [ "$1" = 'disconnect' ]; then
                old_pid=$(cat "$0.pid")
                if /bin/kill -0 "$old_pid" 2>/dev/null; then
                    printf 'Connect capability is unavailable. Another Cisco Secure Client application acquired it.\n'
                    exit 1
                fi
                exit 0
            fi
            trap '' TERM
            printf '%s' "$$" > "$0.pid"
            printf 'Password: '
            IFS= read -r answer
            printf 'Second Password: '
            IFS= read -r answer
            exec /bin/sleep 30
            """)
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = VPNProfile()
        profile.server = "https://vpn.example.com"
        profile.username = "alice"
        let started = AsyncStream<Void>.makeStream()
        let operation = CLIProcess(
            executable: url, request: .connect(profile, VaultEntry(password: "synthetic-password")),
            onPhase: { phase in
                if phase == .sentPassword { started.continuation.yield(()) }
            }, manualOTP: "123456")
        let task = Task { await operation.run() }
        for await _ in started.stream { break }
        let pid = try #require(Int32(try String(contentsOfFile: url.path + ".pid", encoding: .utf8)))
        operation.cancel()
        checkEqual(await task.value, .failed(.cancelled))
        checkEqual(Darwin.kill(pid, 0), -1)
        checkEqual(errno, ESRCH)
        checkEqual(await CLIProcess(executable: url, request: .disconnect).run(), .state(.disconnected))
        started.continuation.finish()
    }
}
