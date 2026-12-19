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

    @Test func testCancellationCompletesPromptly() async throws {
        let (directory, url) = try fixture("exec /bin/sleep 30")
        defer { try? FileManager.default.removeItem(at: directory) }
        let operation = CLIProcess(executable: url, request: .state)
        let task = Task { await operation.run() }
        try await Task.sleep(nanoseconds: 100_000_000)
        operation.cancel()
        let result = await task.value
        checkEqual(result, .failed(.cancelled))
    }

    private static let login = """
        printf '** unable to get tty! (using stdin), password will echo **\nPassword/OTP '
        IFS= read -r otp; printf '%s\n' "$otp"
        printf 'VPN Password '
        IFS= read -r pass; printf '%s\n' "$pass"
        [ "$pass" = 'old-pass' ] || exit 9

        """

    private func change(
        _ script: String, replies: [PasswordChangeReply]
    ) async throws -> (CLIResult, CLIProcess, [PasswordChangePrompt]) {
        let (directory, url) = try fixture(Self.login + script)
        defer { try? FileManager.default.removeItem(at: directory) }
        var p = VPNProfile()
        p.server = "https://vpn.example.com"
        p.username = "alice"
        let vault = VaultEntry(
            password: "old-pass", token: try TOTPToken.parse("otpauth://totp/test?secret=JBSWY3DPEHPK3PXP"))
        let recorder = Recorder(replies)
        let operation = CLIProcess(
            executable: url, request: .connect(p, vault), onNewPassword: { await recorder.next($0) })
        let result = await operation.run()
        return (result, operation, await recorder.prompts)
    }

    private actor Recorder {
        var prompts: [PasswordChangePrompt] = []
        private var replies: [PasswordChangeReply]
        init(_ replies: [PasswordChangeReply]) { self.replies = replies }
        func next(_ prompt: PasswordChangePrompt) -> PasswordChangeReply {
            prompts.append(prompt)
            return replies.isEmpty ? .cancel : replies.removeFirst()
        }
    }

    private static let readNew = """
        printf 'New Password: '
        IFS= read -r a; printf '%s\n' "$a"
        printf 'Verify Password: '
        IFS= read -r b; printf '%s\n' "$b"

        """

    @Test func testExpiredPasswordIsChangedAfterLoginFailedText() async throws {
        let (result, operation, prompts) = try await change(
            "printf 'Login failed.\\nPassword expired, you must enter a new password to continue.\\n'\n" + Self.readNew
                + """
                [ "$a" = 'New pass failed' ] && [ "$b" = "$a" ] || exit 12
                printf ' >> state: Connected\n'
                """, replies: [.submit("New pass failed")])
        checkEqual(result, .state(.connected))
        checkEqual(operation.passwordOutcome, .changed("New pass failed"))
        checkEqual(
            prompts,
            [
                PasswordChangePrompt(
                    optional: false, notice: "Password expired, you must enter a new password to continue.")
            ])
    }

    @Test func testRejectedNewPasswordIsAskedAgainWithReason() async throws {
        let (result, operation, prompts) = try await change(
            Self.readNew + "printf 'The new password is too short.\\n'\n" + Self.readNew
                + "[ \"$a\" = 'Longer-2' ] || exit 12\nprintf ' >> state: Connected\\n'",
            replies: [.submit("x1"), .submit("Longer-2")])
        checkEqual(result, .state(.connected))
        checkEqual(operation.passwordOutcome, .changed("Longer-2"))
        checkEqual(prompts.last?.notice, "The new password is too short.")
    }

    @Test func testCancelledChangeSendsNothing() async throws {
        let (result, operation, _) = try await change(
            "printf 'Password expired.\\n'\n" + Self.readNew + "printf ' >> state: Connected\\n'", replies: [.cancel])
        checkEqual(result, .failed(.passwordExpired))
        checkEqual(operation.passwordOutcome, .none)
    }

    @Test func testOptionalChangeCanBePostponed() async throws {
        let (result, operation, prompts) = try await change(
            "printf 'Password expiring in 3 day(s), if you wish to change now enter a new password.\\n'\n"
                + Self.readNew + "[ -z \"$a$b\" ] || exit 12\nprintf ' >> state: Connected\\n'",
            replies: [.keepCurrent])
        checkEqual(result, .state(.connected))
        checkEqual(operation.passwordOutcome, .none)
        checkEqual(prompts.first?.optional, true)
    }

    @Test func testChangeFollowedByNewLoginIsNotLost() async throws {
        let (result, operation, _) = try await change(
            Self.readNew + "printf 'Password change succeeded.\\nPassword/OTP '\nIFS= read -r c",
            replies: [.submit("N-1")])
        checkEqual(result, .failed(.passwordChanged))
        checkEqual(operation.passwordOutcome, .changed("N-1"))
    }

    @Test func testUnknownOutcomeIsReportedAsUnconfirmed() async throws {
        let (result, operation, _) = try await change(Self.readNew + "exit 0", replies: [.submit("N-1")])
        checkEqual(result, .failed(.passwordUnconfirmed))
        checkEqual(operation.passwordOutcome, .unconfirmed)
    }

    @Test func testPolicyRejectionKeepsOldPassword() async throws {
        let (result, operation, _) = try await change(
            Self.readNew + "printf 'Password change failed.\\nLogin failed.\\n'", replies: [.submit("N-1")])
        checkEqual(result, .failed(.passwordRejected))
        checkEqual(operation.passwordOutcome, .rejected)
        checkEqual(operation.serverReason, "Password change failed.")
    }

    @Test func testRefusalKeepsTheServerReason() async throws {
        let (result, operation, prompts) = try await change(
            "printf '  >> error: Login denied.  Account of alice is closed.\\n'\n/bin/sleep 2", replies: [])
        checkEqual(result, .failed(.authentication))
        checkEqual(operation.serverReason, "Login denied.  Account of ••• is closed.")
        checkEqual(prompts, [])
    }

    @Test func testNewPasswordPromptBeforeLoginIsRefused() async throws {
        let (directory, url) = try fixture("printf 'New Password: '\nIFS= read -r a")
        defer { try? FileManager.default.removeItem(at: directory) }
        var p = VPNProfile()
        p.server = "https://vpn.example.com"
        p.username = "alice"
        let vault = VaultEntry(
            password: "old-pass", token: try TOTPToken.parse("otpauth://totp/test?secret=JBSWY3DPEHPK3PXP"))
        let result = await CLIProcess(
            executable: url, request: .connect(p, vault), onNewPassword: { _ in .submit("leak") }
        ).run()
        checkEqual(result, .failed(.unsupported))
    }
}
