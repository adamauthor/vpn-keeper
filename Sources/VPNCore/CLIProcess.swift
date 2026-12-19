import Darwin
import Foundation

public enum CLIResult: Equatable {
    case state(VPNState)
    case failed(VPNFailure)
}

public enum CLIPhase: String, Codable {
    case startingState, startingConnection, startingDisconnect
    case sentGroup, sentUsername, sentOTP, sentPassword, sentPasswordAndOTP, acceptedBanner
    case requestedNewPassword, sentNewPassword, keptPassword
    case connected, failed
}

/// Only the genuine Cisco executable receives credentials, through stdin.
/// Raw output stays in this short-lived object and is never persisted or returned to the UI.
public final class CLIProcess: @unchecked Sendable {
    public enum Request {
        case state
        case connect(VPNProfile, VaultEntry)
        case disconnect
    }
    private let queue = DispatchQueue(label: "kz.local.vpnkeeper.cli.\(UUID().uuidString)")
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let request: Request
    private let executable: URL
    private let onPhase: (@Sendable (CLIPhase) -> Void)?
    private let onStall: (@Sendable (String) -> Void)?
    private let onNewPassword: (@Sendable (PasswordChangePrompt) async -> PasswordChangeReply)?
    /// Итоги для вызывающего кода; читать только после `run()`.
    public private(set) var passwordOutcome = PasswordChangeOutcome.none
    public private(set) var serverReason: String?
    private var newPassword: String?
    private var submitted = false
    private var awaitingReply = false
    private var pendingFailure: VPNFailure?
    private var continuation: CheckedContinuation<CLIResult, Never>?
    private var finished = false
    private var cancelled = false
    private var transcript = ""
    private var conversation: LoginConversation?
    private var deadline: DispatchWorkItem?
    private var echoesPasswords = false
    private var pendingEcho: Data?
    private var echoBuffer = Data()

    public init(
        executable: URL, request: Request, onPhase: (@Sendable (CLIPhase) -> Void)? = nil,
        onStall: (@Sendable (String) -> Void)? = nil,
        onNewPassword: (@Sendable (PasswordChangePrompt) async -> PasswordChangeReply)? = nil
    ) {
        self.executable = executable
        self.request = request
        self.onPhase = onPhase
        self.onStall = onStall
        self.onNewPassword = onNewPassword
        if case .connect(let profile, _) = request { conversation = LoginConversation(profile: profile) }
    }

    public func run() async -> CLIResult {
        await withTaskCancellationHandler(
            operation: {
                await withCheckedContinuation { continuation in
                    queue.async { self.start(continuation) }
                }
            }, onCancel: { self.cancel() })
    }

    public func cancel() {
        queue.async {
            self.cancelled = true
            self.finish(.failed(.cancelled))
        }
    }

    private func start(_ continuation: CheckedContinuation<CLIResult, Never>) {
        self.continuation = continuation
        if cancelled || finished {
            continuation.resume(returning: .failed(.cancelled))
            self.continuation = nil
            return
        }
        process.executableURL = executable
        switch request {
        case .state:
            process.arguments = ["state"]
            onPhase?(.startingState)
        case .disconnect:
            process.arguments = ["disconnect"]
            onPhase?(.startingDisconnect)
        case .connect(let profile, _):
            process.arguments = ["-s", "connect", profile.server]
            onPhase?(.startingConnection)
        }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        // Do not copy user credentials into arguments, environment variables, or shell scripts.
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            self?.queue.async { [weak self] in self?.receive(data) }
        }
        process.terminationHandler = { [weak self] _ in
            // Let already delivered pipe reads reach the serial queue first.
            self?.queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.exited() }
        }
        do { try process.run() } catch {
            finish(.failed(.service))
            return
        }
        let timeout: TimeInterval
        if case .connect = request { timeout = 120 } else { timeout = 12 }
        armDeadline(timeout, .timeout)
    }

    private func armDeadline(_ seconds: TimeInterval, _ failure: VPNFailure) {
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.finish(.failed(failure)) }
        deadline = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func receive(_ data: Data) {
        guard !finished else { return }
        let filtered = removeExpectedEcho(data)
        guard !filtered.isEmpty else { return }
        let text = String(decoding: filtered, as: UTF8.self)
        if (transcript + text).lowercased().contains("password will echo") { echoesPasswords = true }
        transcript += text
        guard transcript.utf8.count <= 65536 else {
            finish(.failed(.unsupported))
            return
        }
        let action = conversation?.receive(text)
        if case .requestNewPassword(let optional) = action {
            requestNewPassword(optional: optional)
            return
        }
        if let failure = CLIText.failure(transcript) {
            failSoon(failure)
            return
        }
        guard let action, pendingFailure == nil, !awaitingReply else { return }
        switch action {
        case .requestNewPassword: break
        case .connected: finish(.state(.connected))
        case .fail(let failure): failSoon(failure)
        case .send(let field):
            var delay: TimeInterval = 0
            if case .connect(_, let vault) = request {
                switch field {
                case .otp, .passwordPlusOTP:
                    let remaining = vault.token.secondsRemaining()
                    if remaining < 5 { delay = remaining + 0.3 }
                default: break
                }
            }
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.respond(field) }
        }
    }

    /// Отказ во входе закрываем через секунду: следом может прийти причина или предложение сменить пароль.
    private func failSoon(_ failure: VPNFailure) {
        guard case .connect = request, failure == .authentication else {
            finish(.failed(failure))
            return
        }
        guard pendingFailure == nil else { return }
        pendingFailure = failure
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let failure = self.pendingFailure else { return }
            self.finish(.failed(failure))
        }
    }

    private func requestNewPassword(optional: Bool) {
        guard !awaitingReply else { return }
        pendingFailure = nil
        let notice = (submitted ? PasswordText.rejectionLine(transcript) : PasswordText.expiryLine(transcript))
            .map(sanitized)
        // Повторный запрос после отправки означает, что предыдущий вариант не принят.
        if submitted { passwordOutcome = .rejected }
        submitted = false
        newPassword = nil
        // Старые сообщения уже учтены: «Login failed» до смены пароля не должно оборвать её.
        transcript = ""
        onPhase?(.requestedNewPassword)
        guard let onNewPassword else {
            if optional { answer(.keepCurrent) } else { finish(.failed(.passwordExpired)) }
            return
        }
        awaitingReply = true
        armDeadline(300, .passwordExpired)
        let prompt = PasswordChangePrompt(optional: optional, notice: notice)
        Task { [weak self] in
            let reply = await onNewPassword(prompt)
            self?.queue.async { [weak self] in self?.answer(reply) }
        }
    }

    private func answer(_ reply: PasswordChangeReply) {
        awaitingReply = false
        guard !finished else { return }
        guard process.isRunning else {
            finish(.failed(.passwordExpired))
            return
        }
        switch reply {
        case .cancel:
            finish(.failed(.passwordExpired))
            return
        case .keepCurrent: newPassword = ""
        case .submit(let value): newPassword = value
        }
        armDeadline(120, .timeout)
        conversation?.newPasswordProvided()
        respond(.newPassword)
    }

    private func respond(_ field: LoginConversation.Field) {
        guard !finished, process.isRunning, case .connect(let profile, let vault) = request else { return }
        do {
            let value: String
            switch field {
            case .group(let group): value = group
            case .username: value = profile.username
            case .password: value = vault.password
            case .otp: value = try vault.token.code()
            case .passwordPlusOTP: value = vault.password + (try vault.token.code())
            case .acceptBanner: value = "y"
            case .newPassword, .verifyPassword: value = newPassword ?? ""
            }
            if echoesPasswords, !value.isEmpty {
                switch field {
                case .otp, .password, .passwordPlusOTP, .newPassword, .verifyPassword:
                    pendingEcho = Data(value.utf8)
                    echoBuffer = Data()
                default: break
                }
            }
            try input.fileHandleForWriting.write(contentsOf: Data((value + "\n").utf8))
            // Эхо ответа вырезается вместе с переводом строки; возвращаем его, чтобы сообщение не слиплось с вопросом.
            transcript += "\n"
            switch field {
            case .group: onPhase?(.sentGroup)
            case .username: onPhase?(.sentUsername)
            case .otp: onPhase?(.sentOTP)
            case .password: onPhase?(.sentPassword)
            case .passwordPlusOTP: onPhase?(.sentPasswordAndOTP)
            case .acceptBanner:
                // Баннер показывают только после успешной проверки, значит новый пароль принят.
                if submitted, let newPassword { passwordOutcome = .changed(newPassword) }
                onPhase?(.acceptedBanner)
            case .newPassword: onPhase?(value.isEmpty ? .keptPassword : .sentNewPassword)
            case .verifyPassword: submitted = !value.isEmpty
            }
        } catch { finish(.failed(.unsupported)) }
    }

    /// Последняя строка Cisco, на которой застрял вход, — чтобы видеть новый вид запроса без сырого журнала.
    /// Секреты и логин вычищаются; длинные строки не отдаются.
    private func stalledPrompt() -> String? {
        guard
            let line = transcript.replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
                .last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?
                .trimmingCharacters(in: .whitespaces), line.count <= 120
        else { return nil }
        return sanitized(line)
    }

    private func sanitized(_ text: String) -> String {
        var line = text
        if case .connect(let profile, let vault) = request {
            var secrets = [vault.password, profile.username, newPassword ?? ""]
            if let code = try? vault.token.code() { secrets.append(code) }
            for secret in secrets where !secret.isEmpty {
                line = line.replacingOccurrences(of: secret, with: "•••")
            }
        }
        return line.replacingOccurrences(of: #"\d{6,}"#, with: "•••", options: .regularExpression)
    }

    /// Итог смены пароля и точная причина отказа; вызывается один раз, пока журнал ещё не очищен.
    private func settle(_ result: CLIResult) -> CLIResult {
        guard case .connect = request else { return result }
        if submitted, let newPassword {
            if result == .state(.connected) || PasswordText.isChanged(transcript) {
                passwordOutcome = .changed(newPassword)
            } else if passwordOutcome != .changed(newPassword) {
                passwordOutcome = PasswordText.isRejected(transcript) ? .rejected : .unconfirmed
            }
        }
        serverReason = PasswordText.reason(transcript).map(sanitized)
        guard case .failed(let failure) = result else { return result }
        // Эти причины не связаны с паролем и важнее итога его смены.
        guard [.authentication, .network, .timeout, .unsupported, .passwordExpired].contains(failure) else {
            return result
        }
        switch passwordOutcome {
        case .changed: return .failed(.passwordChanged)
        case .unconfirmed: return .failed(.passwordUnconfirmed)
        case .rejected: return .failed(.passwordRejected)
        case .none: return PasswordText.isExpired(transcript) ? .failed(.passwordExpired) : result
        }
    }

    private func removeExpectedEcho(_ data: Data) -> Data {
        guard let expected = pendingEcho else { return data }
        echoBuffer.append(data)
        let candidate = Data(echoBuffer.drop(while: { $0 == 10 || $0 == 13 }))
        if expected.starts(with: candidate) { return Data() }
        if candidate.starts(with: expected) {
            let suffix = candidate.dropFirst(expected.count)
            if let first = suffix.first, first == 10 || first == 13 {
                pendingEcho = nil
                echoBuffer = Data()
                return Data(suffix.drop(while: { $0 == 10 || $0 == 13 }))
            }
        }
        let result = echoBuffer
        pendingEcho = nil
        echoBuffer = Data()
        return result
    }

    private func exited() {
        guard !finished else { return }
        if let failure = pendingFailure ?? CLIText.failure(transcript) {
            finish(.failed(failure))
            return
        }
        let state = CLIText.state(transcript)
        switch request {
        case .connect:
            finish(state == .connected ? .state(.connected) : .failed(.network))
        case .state:
            finish(state != .unknown ? .state(state) : .failed(.service))
        case .disconnect:
            finish(process.terminationStatus == 0 ? .state(.disconnected) : .failed(.service))
        }
    }

    private func finish(_ outcome: CLIResult) {
        guard !finished else { return }
        finished = true
        let result = settle(outcome)
        pendingFailure = nil
        if result == .state(.connected) { onPhase?(.connected) } else if case .failed = result { onPhase?(.failed) }
        deadline?.cancel()
        deadline = nil
        output.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
            let child = process
            queue.asyncAfter(deadline: .now() + 2) {
                if child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
            }
        }
        if result == .failed(.timeout) || result == .failed(.unsupported), let stall = stalledPrompt() {
            onStall?(stall)
        }
        // No raw transcript survives completion, including echoed responses.
        transcript = ""
        newPassword = nil
        conversation = nil
        pendingEcho = nil
        echoBuffer = Data()
        continuation?.resume(returning: result)
        continuation = nil
    }
}
