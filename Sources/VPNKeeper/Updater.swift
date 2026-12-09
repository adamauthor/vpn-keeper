import AppKit
import Foundation
import Security
import VPNCore

/// Обновления внутри приложения: раз в 6 часов смотрит последний релиз на GitHub, скачивает архив своей архитектуры,
/// проверяет подпись Ed25519 и подпись кода, затем заменяет приложение и перезапускает его.
/// Туннель Cisco при перезапуске не рвётся: им управляет сервис Cisco, а не VPN Keeper.
@MainActor
final class Updater: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case downloading(String)
        case ready(String)
        case installing
        case failed(String)
        case unavailable(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastCheck: Date?
    @Published var autoInstall: Bool {
        didSet { UserDefaults.standard.set(autoInstall, forKey: "autoInstallUpdates") }
    }

    /// Можно ли сейчас перезапуститься (не идёт подключение к Cisco).
    var canRestart: () -> Bool = { true }
    var beforeRestart: () -> Void = {}

    let currentVersion: AppVersion?
    private let repository: String?
    private let publicKey: String?
    private var prepared: (version: AppVersion, app: URL)?
    private var timers: [Timer] = []
    private static let checkInterval: TimeInterval = 6 * 60 * 60
    private static let bundleID = "kz.local.VPNKeeper"
    static let updatedFromKey = "updatedFromVersion"

    /// Первый запуск после автообновления: вернуть прежнюю версию и снять отметку.
    static func takeUpdatedFrom() -> String? {
        guard let version = UserDefaults.standard.string(forKey: updatedFromKey) else { return nil }
        UserDefaults.standard.removeObject(forKey: updatedFromKey)
        return version
    }

    init(bundle: Bundle = .main) {
        let info = bundle.infoDictionary ?? [:]
        currentVersion = (info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init)
        repository = (info["VPNKeeperUpdateRepository"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        publicKey = (info["VPNKeeperUpdatePublicKey"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        autoInstall = UserDefaults.standard.object(forKey: "autoInstallUpdates") as? Bool ?? true
        if currentVersion == nil || repository == nil || publicKey == nil {
            phase = .unavailable("Эта сборка без ключа обновлений: обновляйте её вручную.")
        }
    }

    var statusText: String {
        switch phase {
        case .idle: return "Проверка обновлений ещё не выполнялась."
        case .checking: return "Проверка обновлений…"
        case .upToDate: return "Установлена последняя версия."
        case .downloading(let version): return "Загрузка версии \(version)…"
        case .ready(let version):
            return autoInstall
                ? "Версия \(version) загружена и установится, как только Cisco не будет занят."
                : "Версия \(version) загружена и готова к установке."
        case .installing: return "Установка обновления и перезапуск…"
        case .failed(let message), .unavailable(let message): return message
        }
    }

    var canCheck: Bool {
        switch phase {
        case .unavailable, .checking, .downloading, .installing: return false
        default: return true
        }
    }

    var readyVersion: String? {
        if case .ready(let version) = phase { return version }
        return nil
    }

    func start() {
        guard repository != nil, publicKey != nil else { return }
        let first = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        let periodic = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        // Готовое обновление ставится в ближайшую спокойную минуту.
        let installer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.autoInstall, self.readyVersion != nil, self.canRestart() else { return }
                self.install()
            }
        }
        timers = [first, periodic, installer]
    }

    func check() {
        guard let repository, let publicKey, let currentVersion else { return }
        switch phase {
        case .checking, .downloading, .installing: return
        case .ready: if prepared != nil { return }
        default: break
        }
        phase = .checking
        Task {
            do {
                phase = try await fetch(repository: repository, publicKey: publicKey, current: currentVersion)
            } catch {
                phase = .failed("Не удалось проверить обновления: \(Self.describe(error))")
            }
            lastCheck = Date()
            if autoInstall, readyVersion != nil, canRestart() { install() }
        }
    }

    private func fetch(repository: String, publicKey: String, current: AppVersion) async throws -> Phase {
        // Скрытая настройка для проверки обновления локальным сервером: defaults write kz.local.VPNKeeper updateFeedURL …
        let override = UserDefaults.standard.string(forKey: "updateFeedURL").flatMap(URL.init(string:))
            .flatMap { UpdateRelease.isAllowed($0) ? $0 : nil }
        guard let api = override ?? URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            throw KeeperError("неверный адрес репозитория")
        }
        let (data, response) = try await get(api, accept: "application/vnd.github+json")
        if (response as? HTTPURLResponse)?.statusCode == 404 { return .upToDate }
        guard let release = try UpdateRelease.parse(data, architecture: Self.architecture),
            release.version > current
        else { return .upToDate }

        let version = release.version.description
        phase = .downloading(version)
        let (signature, _) = try await get(release.signature)
        let (archive, _) = try await get(release.archive)
        guard UpdateSignature.isValid(archive: archive, signature: signature, publicKey: publicKey) else {
            throw KeeperError("подпись архива \(version) не совпадает — обновление отклонено")
        }
        let app = try unpack(archive, version: release.version)
        prepared = (release.version, app)
        return .ready(version)
    }

    private func get(_ url: URL, accept: String? = nil) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("VPN-Keeper/\(currentVersion?.description ?? "dev")", forHTTPHeaderField: "User-Agent")
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200, status != 404 {
            throw KeeperError("GitHub ответил \(status)")
        }
        return (data, response)
    }

    /// Распаковка и проверка: тот же идентификатор, ожидаемая версия, целая подпись кода того же издателя.
    private func unpack(_ archive: Data, version: AppVersion) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("VPNKeeperUpdate-\(version)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let zip = folder.appendingPathComponent("update.zip")
        try archive.write(to: zip)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zip.path, folder.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw KeeperError("архив обновления не распаковался") }
        let app = folder.appendingPathComponent("VPN Keeper.app", isDirectory: true)
        guard let info = Bundle(url: app)?.infoDictionary,
            info["CFBundleIdentifier"] as? String == Self.bundleID,
            (info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init) == version
        else { throw KeeperError("в архиве не то приложение или не та версия") }
        try Self.verifyCodeSignature(of: app)
        return app
    }

    /// Новая сборка должна быть подписана тем же сертификатом, что и текущая: иначе Связка ключей перестанет
    /// отдавать пароль, а подмена кода стала бы возможной. Ad-hoc-сборки (свои локальные) проверяются только на целостность.
    private static func verifyCodeSignature(of app: URL) throws {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode) == errSecSuccess, let staticCode else {
            throw KeeperError("не удалось прочитать подпись нового приложения")
        }
        var requirement: SecRequirement?
        var selfCode: SecCode?
        var selfStatic: SecStaticCode?
        var info: CFDictionary?
        if SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode,
            SecCodeCopyStaticCode(selfCode, [], &selfStatic) == errSecSuccess, let selfStatic,
            SecCodeCopySigningInformation(selfStatic, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32,
            flags & SecCodeSignatureFlags.adhoc.rawValue == 0
        {
            SecCodeCopyDesignatedRequirement(selfStatic, [], &requirement)
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess else {
            throw KeeperError("подпись кода нового приложения не совпадает с установленным")
        }
    }

    func install() {
        guard let prepared, readyVersion != nil else { return }
        let target = Bundle.main.bundleURL
        let parent = target.deletingLastPathComponent()
        guard target.pathExtension == "app", FileManager.default.isWritableFile(atPath: parent.path),
            !target.path.contains("/AppTranslocation/")
        else {
            phase = .failed(
                "Нет прав на замену \(target.path). Переместите VPN Keeper в «Программы» или обновите вручную.")
            return
        }
        let script = prepared.app.deletingLastPathComponent().appendingPathComponent("install.sh")
        let backup = parent.appendingPathComponent(".VPN Keeper.app.previous")
        let body = """
            #!/bin/sh
            # Ждём выхода VPN Keeper, меняем приложение (с откатом при ошибке) и запускаем новое.
            pid="$1"; new="$2"; target="$3"; backup="$4"
            while kill -0 "$pid" 2>/dev/null; do sleep 0.3; done
            rm -rf "$backup"
            if mv "$target" "$backup"; then
              if mv "$new" "$target"; then rm -rf "$backup"; else mv "$backup" "$target"; fi
            fi
            /usr/bin/open "$target"
            """
        do {
            try body.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                script.path, String(ProcessInfo.processInfo.processIdentifier), prepared.app.path, target.path,
                backup.path,
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            phase = .failed("Не удалось запустить установку: \(Self.describe(error))")
            return
        }
        phase = .installing
        // Новая сборка после запуска сразу попросит доступ к связке ключей (см. AppDelegate).
        UserDefaults.standard.set(currentVersion?.description ?? "", forKey: Self.updatedFromKey)
        beforeRestart()
        NSApp.terminate(nil)
    }

    private static var architecture: String {
        #if arch(arm64)
            return "arm64"
        #else
            return "x86_64"
        #endif
    }

    private static func describe(_ error: Error) -> String {
        (error as? KeeperError)?.message ?? error.localizedDescription
    }
}
