import AppKit
import Combine
import Foundation
import Network
import ServiceManagement
import VPNCore

@MainActor
final class KeeperModel: ObservableObject {
    @Published var profile: VPNProfile
    @Published var passwordDraft = ""
    @Published var otpDraft = ""
    @Published var otpMode: OTPMode = .manual
    @Published var telegramUserDraft = ""
    @Published var telegramTokenDraft = ""
    @Published var telegramEnabled = false
    @Published var telegramNotice = ""
    private var telegram: TelegramKeeper?
    private var telegramTask: Task<Void, Never>?
    private var telegramStatusTask: Task<Void, Never>?
    private let statusMonitor = VPNStatusMonitor()
    private var checkedAt: Date? { statusMonitor.checkedAt }
    private var checkedState: VPNState? { statusMonitor.state }
    private var statusOperation: CiscoCommandOperation?
    private(set) var disconnectTask: Task<Void, Never>?
    private var pendingDisconnect = false
    @Published var pendingToken: TOTPToken?
    @Published var hasSavedCredentials: Bool
    @Published var keepConnected: Bool
    @Published var loginEnabled = false
    @Published var loginNeedsApproval = false
    @Published var state = "Проверка Cisco…"
    @Published var detail = ""
    @Published var diagnostic = ""
    @Published var busy = false {
        didSet {
            if !busy, pendingDisconnect {
                pendingDisconnect = false
                disconnect()
            }
        }
    }
    @Published var connected = false
    @Published var importing = false
    @Published var importPreview: QRImportResult?
    @Published var events: [String] = []

    private let defaults: UserDefaults
    private let credentials: ProfileCredentialStore
    private let cisco: CiscoController
    private let monitor = NWPathMonitor()
    private var networkAvailable = false
    private var sleeping = false
    private var locked = false
    private var retry = RetryPolicy()
    private var retryAt: Date?
    private var active: CiscoCommandOperation?
    private var lastConnectMayHaveSentOTP = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var nextProbe = Date.distantPast
    private var reconnectState: AutomaticReconnectState { AutomaticReconnectState(defaults: defaults) }
    private var automaticBlocked: Bool {
        get { reconnectState.blocked }
        set { reconnectState.blocked = newValue }
    }
    private var diagnosticsPassed = false
    private var generation = 0
    private var startupTask: Task<Void, Never>?
    private var savedProfile: VPNProfile?
    private var statusSubscription: AnyCancellable?
    private var lastConnectTrace: [String] = []
    private var lastFailure: String?
    private var lastAttempt: Date?

    static let ciscoPaths = ["/opt/cisco/secureclient/bin/vpn", "/opt/cisco/anyconnect/bin/vpn"]
    var executable: URL? {
        cisco.executable
    }
    var edited: Bool { profile != savedProfile || !passwordDraft.isEmpty || pendingToken != nil }
    var tokenDescription: String {
        if let token = pendingToken {
            return "\(token.label) · \(token.digits) цифр · \(token.period) сек. · сохранить"
        }
        return "QR настройки TOTP или экспорт Google Authenticator · необязательно для ручного режима"
    }

    init(
        defaults: UserDefaults = .standard, credentials: ProfileCredentialStore? = nil,
        cisco: CiscoController? = nil, networkAvailable: Bool = false, startServices: Bool = true
    ) {
        self.defaults = defaults
        self.cisco = cisco ?? InstalledCiscoController()
        self.networkAvailable = networkAvailable
        let profileStore = credentials ?? KeychainProfileStore()
        self.credentials = profileStore
        let stored = defaults.data(forKey: "profile").flatMap { try? JSONDecoder().decode(VPNProfile.self, from: $0) }
        profile = stored ?? VPNProfile()
        savedProfile = stored
        hasSavedCredentials = defaults.bool(forKey: "hasCredentials")
        keepConnected = defaults.bool(forKey: "keepConnected")
        if defaults.bool(forKey: "hasPendingImportedToken") {
            if let entry = try? profileStore.load(interactive: false) {
                pendingToken = entry.token
                detail = "QR импортирован локально. Заполните недостающие поля и нажмите «Подключить»."
            }
        }
        otpMode = OTPMode(rawValue: defaults.string(forKey: "otpMode") ?? "") ?? .manual
        telegramUserDraft = defaults.string(forKey: "telegramUserID") ?? ""
        telegramEnabled = defaults.bool(forKey: "telegramEnabled")
        if otpMode == .manual { setKeeping(false) }
        guard startServices else { return }
        configureTelegram()
        refreshLoginStatus()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let wasAvailable = self.networkAvailable
                self.networkAvailable = path.status == .satisfied
                if !self.networkAvailable {
                    self.generation += 1
                    self.telegram?.cancelOTP()
                    self.active?.cancel()
                    self.cancelStatusProbe()
                    self.state = "Ожидание сети"
                    self.connected = false
                } else if !wasAvailable {
                    self.nextProbe = .distantPast
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "kz.local.VPNKeeper.network"))
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(
            workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in self?.suspend() }
            })
        observers.append(
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    self?.sleeping = false
                    self?.nextProbe = Date().addingTimeInterval(5)
                    self?.state = "Проверка после сна…"
                }
            })
        observers.append(
            workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    self?.locked = true
                    self?.generation += 1
                    self?.telegram?.cancelOTP()
                    self?.active?.cancel()
                    self?.cancelStatusProbe()
                }
            })
        observers.append(
            workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in
                    self?.locked = false
                    self?.nextProbe = .distantPast
                }
            })
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.publishRuntime()
                await self?.tick()
                self?.publishRuntime()
            }
        }
        statusSubscription = objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.publishRuntime() }
        }
        publishRuntime()
        startupTask = Task { await diagnose() }
    }

    private func publishRuntime() {
        var status: [String: Any] = [
            "updatedAt": ISO8601DateFormatter().string(from: Date()),
            "state": state, "detail": detail, "diagnostic": diagnostic, "busy": busy,
            "networkAvailable": networkAvailable, "sleeping": sleeping, "locked": locked,
            "diagnosticsPassed": diagnosticsPassed, "automaticBlocked": automaticBlocked,
            "hasSavedCredentials": hasSavedCredentials, "hasSavedProfile": savedProfile != nil,
            "connectTrace": lastConnectTrace,
        ]
        if let lastFailure { status["lastFailure"] = lastFailure }
        if let lastAttempt { status["lastAttempt"] = ISO8601DateFormatter().string(from: lastAttempt) }
        if let retryAt { status["retryAt"] = ISO8601DateFormatter().string(from: retryAt) }
        if let data = try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]) {
            defaults.set(data, forKey: "runtimeStatus")
        }
    }

    private func log(_ text: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        events.insert("\(stamp)  \(text)", at: 0)
        if events.count > 15 { events.removeLast() }
    }

    private func setKeeping(_ enabled: Bool) {
        keepConnected = enabled
        defaults.set(enabled, forKey: "keepConnected")
    }

    func saveTelegram() {
        guard !busy else { return }
        do {
            guard let id = Int64(telegramUserDraft), id > 0 else {
                throw KeeperError("Укажите положительный Telegram user ID.")
            }
            if !telegramTokenDraft.isEmpty {
                let token = telegramTokenDraft
                guard token.range(of: #"^[0-9]+:[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
                    throw KeeperError("Неверный формат токена Telegram.")
                }
                try KeychainStore.save(VaultEntry(password: token), account: "telegram-bot")
            }
            guard let savedToken = try KeychainStore.load(interactive: true, account: "telegram-bot")?.password else {
                throw KeeperError("Введите токен бота.")
            }
            let previousID = defaults.string(forKey: "telegramUserID")
            if previousID != String(id) || !telegramTokenDraft.isEmpty {
                defaults.removeObject(forKey: "telegramMessageID")
                defaults.removeObject(forKey: "telegramStatusCreationID")
            }
            defaults.set(String(id), forKey: "telegramUserID")
            defaults.set(telegramEnabled, forKey: "telegramEnabled")
            telegramTokenDraft = ""
            configureTelegram(token: savedToken)
            telegramNotice = "Настройки Telegram сохранены. Откройте личный чат с ботом и отправьте /start."
        } catch { telegramNotice = (error as? KeeperError)?.message ?? "Не удалось сохранить Telegram." }
    }

    private func configureTelegram(token: String? = nil) {
        telegramTask?.cancel()
        telegramStatusTask?.cancel()
        telegram?.stop()
        telegram = nil
        guard telegramEnabled, let id = Int64(defaults.string(forKey: "telegramUserID") ?? ""), id > 0 else { return }
        let botToken: String
        if let token {
            botToken = token
        } else {
            do {
                guard let saved = try KeychainStore.load(interactive: true, account: "telegram-bot")?.password else {
                    telegramNotice = "Токен Telegram не найден. Сохраните настройки Telegram заново."
                    return
                }
                botToken = saved
            } catch {
                telegramNotice = (error as? KeeperError)?.message ?? "Не удалось прочитать токен Telegram."
                return
            }
        }
        let savedID = (defaults.object(forKey: "telegramMessageID") as? NSNumber)?.int64Value
        let bot = TelegramKeeper(
            api: TelegramAPI(token: botToken), userID: id, messageID: savedID,
            statusCreationID: defaults.string(forKey: "telegramStatusCreationID"))
        bot.willCreateStatus = { [weak self] creationID in
            guard let self else { throw CancellationError() }
            self.defaults.set(creationID, forKey: "telegramStatusCreationID")
            guard self.defaults.synchronize() else {
                throw KeeperError("Не удалось сохранить попытку создания статуса.")
            }
        }
        bot.didRejectStatus = { [weak self] in self?.defaults.removeObject(forKey: "telegramStatusCreationID") }
        bot.mode = otpMode
        bot.canConnect = { [weak self] in
            guard let self else { return false }
            return !self.busy && !self.sleeping && !self.locked && self.networkAvailable && !self.connected
        }
        bot.connect = { [weak self] code in
            guard let self else { return }
            if let code { self.requestManualConnection(code) } else { self.startSavedAutomatic() }
        }
        bot.disconnect = { [weak self] in self?.disconnect() }
        bot.didSaveMessage = { [weak self] id in self?.defaults.set(id, forKey: "telegramMessageID") }
        telegram = bot
        telegramTask = Task {
            while !Task.isCancelled {
                do {
                    try await bot.processNextUpdates()
                } catch {
                    do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                }
            }
        }
        telegramStatusTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await bot.publish(state: self.checkedState, checkedAt: self.checkedAt)
                if bot.statusRecoveryNeeded {
                    self.telegramNotice =
                        "Создание статуса не подтверждено. Нажмите кнопку в полученном сообщении для восстановления. Если сообщения нет, повторно введите и сохраните токен для новой попытки."
                }
                do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            }
        }
    }

    private func startSavedAutomatic() {
        guard !busy, otpMode == .automatic, savedProfile != nil else { return }
        reconnectState.resume()
        keepConnected = reconnectState.keepConnected
        retry.reset()
        retryAt = nil
        Task { await tick(force: true) }
    }

    @discardableResult
    func requestManualConnection(_ code: String) -> Task<Void, Never> {
        guard !busy, !sleeping, !locked, networkAvailable, let executable, let savedProfile else { return Task {} }
        pause()
        let revision = generation
        busy = true
        return Task {
            defer { busy = false }
            guard revision == generation else { return }
            do {
                let validated = try savedProfile.validated()
                guard var credentials = try self.credentials.load(interactive: false) else {
                    throw KeeperError("Сохраните пароль VPN.")
                }
                try credentials.validate(for: validated, requiresToken: false)
                credentials.token = nil
                let current = await execute(executable, .state)
                guard revision == generation else { return }
                guard current == .state(.disconnected) else {
                    var reason = "Cisco не подтвердил отключённое состояние."
                    if case .failed(let failure) = current { reason = failure.message }
                    detail = reason + " Запросите новый код после проверки."
                    telegram?.notice = detail
                    return
                }
                state = "Подключение к VPN…"
                let result = await connectWithGUIRecovery(
                    executable, validated, credentials, revision: revision, manualOTP: code)
                guard revision == generation else { return }
                connected = result == .state(.connected)
                state = connected ? "Cisco VPN подключён" : "VPN не подключён"
                if result == .state(.connecting) || result == .state(.reconnecting) {
                    state = "Cisco устанавливает соединение…"
                }
                detail = "Для следующего подключения потребуется новый код Authenticator."
                if case .failed(let failure) = result { detail = failure.message }
                telegram?.notice = connected ? "VPN подключён." : detail
            } catch {
                detail = (error as? KeeperError)?.message ?? "Не удалось подключить VPN."
                telegram?.notice = detail
            }
        }
    }

    func deleteTOTP() {
        guard !busy else { return }
        do {
            if var entry = try credentials.load(interactive: true) {
                entry.token = nil
                try credentials.save(entry)
            }
            pendingToken = nil
            defaults.removeObject(forKey: "hasPendingImportedToken")
            otpMode = .manual
            defaults.set(otpMode.rawValue, forKey: "otpMode")
            telegram?.mode = .manual
            pause()
            detail = "TOTP-секрет удалён. Профиль и пароль сохранены."
        } catch { detail = error.localizedDescription }
    }

    func refreshLoginStatus() {
        loginEnabled = SMAppService.mainApp.status == .enabled
        loginNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            refreshLoginStatus()
            detail =
                loginNeedsApproval
                ? "Разрешите VPN Keeper в настройках входа macOS." : "Настройка автозапуска обновлена."
        } catch {
            detail = "macOS не удалось изменить автозапуск. Проверьте «Объекты входа» в Системных настройках."
            refreshLoginStatus()
        }
    }

    func save() throws {
        guard !busy else { throw KeeperError("Дождитесь завершения операции Cisco.") }
        guard !importing, importPreview == nil else { throw KeeperError("Завершите выбор аккаунта в окне импорта QR.") }
        let validated = try profile.validated()
        let previous = try credentials.load(interactive: true)
        let token = pendingToken ?? previous?.token
        let entry = VaultEntry(password: passwordDraft.isEmpty ? previous?.password ?? "" : passwordDraft, token: token)
        try entry.validate(for: validated, requiresToken: otpMode == .automatic)
        try credentials.save(entry)
        defaults.set(try JSONEncoder().encode(validated), forKey: "profile")
        defaults.set(true, forKey: "hasCredentials")
        defaults.removeObject(forKey: "hasPendingImportedToken")
        if defaults.string(forKey: "otpMode") != otpMode.rawValue {
            pause()
        }
        defaults.set(otpMode.rawValue, forKey: "otpMode")
        telegram?.mode = otpMode
        profile = validated
        savedProfile = validated
        passwordDraft = ""
        pendingToken = nil
        hasSavedCredentials = true
        automaticBlocked = false
        retry.reset()
        retryAt = nil
        detail = "Настройки сохранены. Секреты находятся в Связке ключей."
        log("Настройки сохранены")
    }

    func saveClicked() {
        do { try save() } catch { detail = error.localizedDescription }
    }

    func importQR(_ url: URL) {
        guard !importing, importPreview == nil else { return }
        importing = true
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) { try QRImport.readAccounts(url) }.value
                if result.requiresSelection {
                    importPreview = result
                    detail = "Выберите аккаунт VPN из QR. Остальные аккаунты не сохраняются."
                } else if let account = result.accounts.first {
                    pendingToken = try result.selectedToken(id: account.id)
                    detail = "QR прочитан локально. Нажмите «Сохранить»."
                }
            } catch {
                detail = (error as? KeeperError)?.message ?? "Не удалось распознать QR. Выберите другое изображение."
            }
            importing = false
        }
    }

    func confirmImport(id: Int) {
        guard let preview = importPreview else { return }
        do {
            pendingToken = try preview.selectedToken(id: id)
            importPreview = nil
            detail = "Аккаунт выбран. Нажмите «Сохранить» или «Подключить»."
        } catch { detail = error.localizedDescription }
    }

    func cancelImport() {
        importPreview = nil
        detail = "Импорт отменён."
    }

    func start() {
        guard !busy else { return }
        let code = otpDraft
        otpDraft = ""
        do { try save() } catch {
            detail = error.localizedDescription
            return
        }
        if otpMode == .manual {
            if [6, 8].contains(code.utf8.count), code.utf8.allSatisfy({ (48...57).contains($0) }) {
                requestManualConnection(code)
            } else if let telegram {
                Task { await telegram.requestConnect() }
            } else {
                detail = "Введите текущий OTP или настройте Telegram."
            }
            return
        }
        setKeeping(true)
        automaticBlocked = false
        retry.reset()
        retryAt = nil
        nextProbe = .distantPast
        Task { await tick(force: true) }
    }

    func pause() {
        setKeeping(false)
        telegram?.cancelOTP()
        otpDraft = ""
        generation += 1
        active?.cancel()
        cancelStatusProbe()
        retryAt = nil
        state = connected ? "VPN подключён · автоподключение выключено" : "Автоподключение выключено"
        detail = "Текущий туннель сохранится. Для отключения используйте кнопку «Отключить VPN»."
        log("Автоподключение выключено")
    }

    func shutdown() {
        telegramTask?.cancel()
        telegramStatusTask?.cancel()
        telegram?.stop()
        generation += 1
        active?.cancel()
        cancelStatusProbe()
    }

    func disconnect() {
        pause()
        if busy {
            pendingDisconnect = true
            return
        }
        guard let executable else { return }
        busy = true
        disconnectTask = Task {
            state = "Отключение…"
            let result = await execute(executable, .disconnect)
            busy = false
            if result == .state(.disconnected) {
                connected = false
                state = "VPN отключён"
                detail = "Автоподключение выключено."
                log("VPN отключён пользователем")
            } else if case .failed(let failure) = result {
                detail = failure.message
            }
        }
    }

    func reset() {
        guard !busy else { return }
        pause()
        do {
            try credentials.delete()
            if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
            ["profile", "hasCredentials", "keepConnected", "automaticBlocked", "hasPendingImportedToken"].forEach(
                defaults.removeObject(forKey:))
            profile = VPNProfile()
            savedProfile = nil
            passwordDraft = ""
            pendingToken = nil
            hasSavedCredentials = false
            detail = "Профиль и секреты удалены. Текущий VPN-туннель не изменён."
            refreshLoginStatus()
        } catch { detail = "Не удалось полностью удалить настройки: " + error.localizedDescription }
    }

    func diagnose() async {
        guard !busy else { return }
        guard let executable else {
            diagnosticsPassed = false
            state = "Нужен Cisco Secure Client"
            diagnostic = "CLI Cisco не найден в /opt/cisco/secureclient/bin/vpn или /opt/cisco/anyconnect/bin/vpn."
            return
        }
        busy = true
        let result = await execute(executable, .state)
        busy = false
        switch result {
        case .state(let status):
            diagnosticsPassed = true
            diagnostic = "CLI Cisco доступен."
            connected = status == .connected
            state = connected ? "Cisco VPN подключён" : "Готов к подключению"
        case .failed(let failure):
            diagnosticsPassed = false
            diagnostic = failure.message
            detail = failure.message
            state = "Требуется внимание"
        }
        nextProbe = Date().addingTimeInterval(5)
    }

    private func execute(_ executable: URL, _ request: CLIProcess.Request, manualOTP: String? = nil) async -> CLIResult
    {
        let connecting: Bool
        if case .connect = request {
            connecting = true
            lastConnectTrace = []
            lastAttempt = Date()
            lastFailure = nil
        } else {
            connecting = false
        }
        guard
            let operation = cisco.command(
                executable: executable, request: request, manualOTP: manualOTP,
                onPhase: { [weak self] phase in
                    guard connecting else { return }
                    Task { @MainActor in
                        self?.lastConnectTrace.append(phase.rawValue)
                        self?.publishRuntime()
                    }
                })
        else { return .failed(.signing) }
        active = operation
        let result = await operation.run()
        if connecting { lastConnectMayHaveSentOTP = await operation.mayHaveSentOTP }
        active = nil
        if case .state = request, case .state(let status) = result {
            statusMonitor.record(.state(status))
            diagnosticsPassed = true
        }
        return result
    }

    private func connectWithGUIRecovery(
        _ executable: URL, _ profile: VPNProfile, _ credentials: VaultEntry, revision: Int, manualOTP: String? = nil
    ) async -> CLIResult {
        let result = await execute(executable, .connect(profile, credentials), manualOTP: manualOTP)
        guard result == .failed(.clientBusy), profile.releaseCiscoGUI, revision == generation,
            !lastConnectMayHaveSentOTP
        else { return result }
        state = "Освобождение управления Cisco…"
        let current = await execute(executable, .state)
        guard revision == generation else { return .failed(.cancelled) }
        if current == .state(.connected) || current == .state(.connecting) || current == .state(.reconnecting) {
            return current
        }
        guard current == .state(.disconnected), await cisco.releaseConnectionControl() else { return result }
        guard revision == generation, manualOTP != nil || keepConnected, !sleeping, !locked, networkAvailable else {
            return .failed(.cancelled)
        }
        log("Закрыт графический Cisco для освобождения управления")
        return await execute(executable, .connect(profile, credentials), manualOTP: manualOTP)
    }

    private func cancelStatusProbe() {
        statusMonitor.invalidate()
        statusOperation?.cancel()
    }

    private func suspend() {
        sleeping = true
        telegram?.cancelOTP()
        generation += 1
        active?.cancel()
        cancelStatusProbe()
        state = "Компьютер спит"
    }

    private func fail(_ failure: VPNFailure) {
        guard failure != .cancelled else { return }
        lastFailure = failure.rawValue
        connected = false
        if failure.retryable, let delay = retry.nextDelay() {
            retryAt = Date().addingTimeInterval(delay)
            state = "Повтор через \(Int(delay)) сек."
            detail = failure.message
            log("Сетевая ошибка; повтор через \(Int(delay)) сек.")
        } else {
            automaticBlocked = true
            retryAt = nil
            state = "Автоподключение приостановлено"
            detail =
                failure.retryable ? "Лимит повторов достигнут. Проверьте сеть и нажмите «Подключить»." : failure.message
            log(failure.retryable ? "Лимит сетевых повторов достигнут" : "Вход остановлен: требуется внимание")
        }
    }

    func tick(force: Bool = false) async {
        guard !sleeping, !locked, networkAvailable else { return }
        guard force || Date() >= nextProbe else { return }
        nextProbe = Date().addingTimeInterval(5)
        guard let executable else { return }
        let revision = generation
        let observation = await statusMonitor.check {
            guard let operation = cisco.command(executable: executable, request: .state, manualOTP: nil, onPhase: nil)
            else { return .failed(.signing) }
            statusOperation = operation
            let result = await operation.run()
            statusOperation = nil
            return result
        }
        guard revision == generation, !busy, let result = observation else { return }
        if case .state = result { diagnosticsPassed = true }
        busy = true
        defer { busy = false }
        switch result {
        case .failed(let failure):
            if keepConnected && !automaticBlocked { fail(failure) } else { diagnostic = failure.message }
            return
        case .state(.connected):
            if !connected { log("Cisco сообщил: VPN подключён") }
            connected = true
            state = "Cisco VPN подключён"
            // Cisco reports global tunnel state. Do not assume which server owns it.
            detail = "Туннель Cisco активен. Адрес текущего туннеля не проверяется."
            retry.reset()
            retryAt = nil
            return
        case .state(.connecting), .state(.reconnecting):
            connected = false
            state = "Cisco устанавливает соединение…"
            return
        case .state:
            connected = false
        }
        guard reconnectState.canReconnect(mode: otpMode), hasSavedCredentials, let savedProfile else {
            if !automaticBlocked { state = "VPN отключён" }
            return
        }
        if let retryAt, retryAt > Date() {
            state = "Повтор через \(max(1, Int(retryAt.timeIntervalSinceNow))) сек."
            return
        }
        do {
            let validated = try savedProfile.validated()
            guard let credentials = try self.credentials.load(interactive: force) else {
                throw KeeperError("Пароль и QR не найдены в Связке ключей. Сохраните настройки заново.")
            }
            try credentials.validate(for: validated)
            state = "Подключение к VPN…"
            detail = "Cisco получает группу, логин, OTP и пароль."
            log("Начата попытка подключения")
            let connectedResult = await connectWithGUIRecovery(executable, validated, credentials, revision: revision)
            guard revision == generation else { return }
            switch connectedResult {
            case .state(.connected):
                connected = true
                state = "Cisco VPN подключён"
                detail = "Автоподключение включено. Проверка состояния каждые 5 секунд."
                retry.reset()
                retryAt = nil
                log("Соединение установлено")
            case .state(.connecting), .state(.reconnecting): state = "Cisco устанавливает соединение…"
            case .failed(let failure): fail(failure)
            default: fail(.network)
            }
        } catch {
            automaticBlocked = true
            state = "Требуется настройка"
            detail = error.localizedDescription
        }
    }
}
