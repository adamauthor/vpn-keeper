import Foundation
import Testing
import VPNCore

@testable import VPNKeeper

@MainActor
private final class MemoryProfileStore: ProfileCredentialStore {
    var entry: VaultEntry?
    var saves = 0
    init(entry: VaultEntry?) { self.entry = entry }
    func load(interactive: Bool) throws -> VaultEntry? { entry }
    func save(_ entry: VaultEntry) throws {
        saves += 1
        self.entry = entry
    }
    func delete() throws { entry = nil }
}

@MainActor
private final class FakeCiscoOperation: CiscoCommandOperation {
    let result: CLIResult
    let sentOTP: Bool
    var waitsForExit = false
    var onRun: () -> Void = {}
    var cancelled = false
    private var continuation: CheckedContinuation<CLIResult, Never>?

    init(_ result: CLIResult, sentOTP: Bool = false) {
        self.result = result
        self.sentOTP = sentOTP
    }

    var mayHaveSentOTP: Bool { get async { sentOTP } }
    func cancel() { cancelled = true }
    func run() async -> CLIResult {
        if waitsForExit {
            return await withCheckedContinuation {
                continuation = $0
                onRun()
            }
        }
        onRun()
        return result
    }
    func exit(_ result: CLIResult) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

@MainActor
private final class FakeCiscoController: CiscoController {
    let executable: URL? = URL(fileURLWithPath: "/synthetic/vpn")
    var states: [CLIResult] = []
    var connections: [FakeCiscoOperation] = []
    var commands: [String] = []
    var codes: [String?] = []
    var releases = 0
    var connectionExited = false
    var requireExitForDisconnect = false

    func command(
        executable: URL, request: CLIProcess.Request, manualOTP: String?, onPhase: (@Sendable (CLIPhase) -> Void)?
    ) -> CiscoCommandOperation? {
        switch request {
        case .state:
            commands.append("state")
            return FakeCiscoOperation(states.isEmpty ? .state(.disconnected) : states.removeFirst())
        case .connect:
            commands.append("connect")
            codes.append(manualOTP)
            guard !connections.isEmpty else {
                Issue.record("Unexpected extra connection")
                return FakeCiscoOperation(.failed(.unsupported))
            }
            return connections.removeFirst()
        case .disconnect:
            commands.append("disconnect")
            return FakeCiscoOperation(
                requireExitForDisconnect && !connectionExited ? .failed(.clientBusy) : .state(.disconnected))
        }
    }
    func releaseConnectionControl() async -> Bool {
        releases += 1
        return true
    }
}

@MainActor
struct KeeperModelTests {
    private func profile() -> VPNProfile {
        var profile = VPNProfile()
        profile.server = "https://vpn.example.com"
        profile.group = "Staff"
        profile.username = "alice"
        return profile
    }

    private func preferences(_ suite: String, mode: OTPMode = .manual) throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(try JSONEncoder().encode(profile()), forKey: "profile")
        defaults.set(mode.rawValue, forKey: "otpMode")
        defaults.set(true, forKey: "hasCredentials")
        return defaults
    }

    private func savedProfile(_ defaults: UserDefaults) throws -> VPNProfile {
        try JSONDecoder().decode(VPNProfile.self, from: #require(defaults.data(forKey: "profile")))
    }

    @Test func manualLoginReleasesGUIAndRetriesOnlyBeforeOTPWasSent() async throws {
        let suite = "VPNKeeperTests." + UUID().uuidString
        let defaults = try preferences(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MemoryProfileStore(entry: VaultEntry(password: "synthetic-password"))
        let cisco = FakeCiscoController()
        cisco.connections = [
            FakeCiscoOperation(.failed(.clientBusy)), FakeCiscoOperation(.state(.connected), sentOTP: true),
        ]
        let model = KeeperModel(
            defaults: defaults, credentials: store, cisco: cisco, networkAvailable: true, startServices: false)
        await model.requestManualConnection("123456").value
        #expect(model.connected)
        #expect(!model.keepConnected)
        #expect(cisco.releases == 1)
        #expect(cisco.commands == ["state", "connect", "state", "connect"])
        #expect(cisco.codes == ["123456", "123456"])
    }

    @Test func manualLoginDoesNotQuitGUIWhenDisabledConnectedOrOTPAlreadySent() async throws {
        for scenario in 0..<3 {
            let suite = "VPNKeeperTests." + UUID().uuidString
            let defaults = try preferences(suite)
            defer { defaults.removePersistentDomain(forName: suite) }
            var saved = profile()
            saved.releaseCiscoGUI = scenario != 0
            defaults.set(try JSONEncoder().encode(saved), forKey: "profile")
            let store = MemoryProfileStore(entry: VaultEntry(password: "synthetic-password"))
            let cisco = FakeCiscoController()
            if scenario == 1 { cisco.states = [.state(.disconnected), .state(.connected)] }
            cisco.connections = [FakeCiscoOperation(.failed(.clientBusy), sentOTP: scenario == 2)]
            let model = KeeperModel(
                defaults: defaults, credentials: store, cisco: cisco, networkAvailable: true, startServices: false)
            await model.requestManualConnection("123456").value
            #expect(cisco.releases == 0)
            #expect(cisco.commands.filter { $0 == "connect" }.count == 1)
            #expect(model.connected == (scenario == 1))
            #expect(!model.keepConnected)
        }
    }

    @Test func disconnectBeforeQueuedManualLoginStartsPreventsAnyConnectionCommand() async throws {
        let suite = "VPNKeeperTests." + UUID().uuidString
        let defaults = try preferences(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MemoryProfileStore(entry: VaultEntry(password: "synthetic-password"))
        let cisco = FakeCiscoController()
        cisco.connections = [FakeCiscoOperation(.state(.connected), sentOTP: true)]
        let model = KeeperModel(
            defaults: defaults, credentials: store, cisco: cisco, networkAvailable: true, startServices: false)
        let queued = model.requestManualConnection("123456")
        #expect(model.busy)
        model.disconnect()
        await queued.value
        let disconnect = try #require(model.disconnectTask)
        await disconnect.value
        #expect(cisco.commands == ["disconnect"])
        #expect(cisco.codes.isEmpty)
        #expect(!model.busy)
        #expect(!model.keepConnected)
        #expect(!model.connected)
    }

    @Test func disconnectDuringLoginWaitsForExitAndPreventsReconnectInBothModes() async throws {
        for mode in [OTPMode.manual, .automatic] {
            let suite = "VPNKeeperTests." + UUID().uuidString
            let defaults = try preferences(suite, mode: mode)
            defer { defaults.removePersistentDomain(forName: suite) }
            let token = try TOTPToken.parse("otpauth://totp/test?secret=JBSWY3DPEHPK3PXP")
            let store = MemoryProfileStore(entry: VaultEntry(password: "synthetic-password", token: token))
            if mode == .automatic { AutomaticReconnectState(defaults: defaults).resume() }
            let cisco = FakeCiscoController()
            cisco.requireExitForDisconnect = true
            let login = FakeCiscoOperation(.state(.connected), sentOTP: true)
            login.waitsForExit = true
            let started = AsyncStream<Void>.makeStream()
            login.onRun = { started.continuation.yield(()) }
            cisco.connections = [login]
            let model = KeeperModel(
                defaults: defaults, credentials: store, cisco: cisco, networkAvailable: true, startServices: false)
            let task = Task {
                if mode == .manual {
                    await model.requestManualConnection("123456").value
                } else {
                    await model.tick(force: true)
                }
            }
            for await _ in started.stream { break }
            model.disconnect()
            #expect(login.cancelled)
            #expect(model.busy)
            #expect(!model.keepConnected)
            #expect(!defaults.bool(forKey: "keepConnected"))
            await model.tick(force: true)
            #expect(!cisco.commands.contains("disconnect"))
            cisco.connectionExited = true
            login.exit(.failed(.cancelled))
            await task.value
            let disconnect = try #require(model.disconnectTask)
            await disconnect.value
            #expect(!model.busy)
            #expect(!model.connected)
            #expect(cisco.commands.filter { $0 == "disconnect" }.count == 1)
            await model.tick(force: true)
            #expect(cisco.commands.filter { $0 == "connect" }.count == 1)
            #expect(!model.keepConnected)
            started.continuation.finish()
        }
    }

    @Test func saveSwitchesManualAutomaticManualWithoutLosingProfilePasswordOrSeed() throws {
        let suite = "VPNKeeperTests." + UUID().uuidString
        let defaults = try preferences(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = try TOTPToken.parse("otpauth://totp/test?secret=JBSWY3DPEHPK3PXP")
        let store = MemoryProfileStore(entry: VaultEntry(password: "synthetic-password", token: token))
        let model = KeeperModel(defaults: defaults, credentials: store, startServices: false)
        #expect(model.otpMode == .manual)
        model.otpMode = .automatic
        try model.save()
        #expect(defaults.string(forKey: "otpMode") == OTPMode.automatic.rawValue)
        #expect(try savedProfile(defaults) == profile())
        #expect(store.entry?.token == token)
        #expect(store.entry?.password == "synthetic-password")
        AutomaticReconnectState(defaults: defaults).resume()
        let automatic = KeeperModel(defaults: defaults, credentials: store, startServices: false)
        #expect(automatic.otpMode == .automatic)
        #expect(automatic.keepConnected)
        automatic.otpMode = .manual
        try automatic.save()
        #expect(!automatic.keepConnected)
        #expect(!defaults.bool(forKey: "keepConnected"))
        let restarted = KeeperModel(defaults: defaults, credentials: store, startServices: false)
        #expect(restarted.otpMode == .manual)
        #expect(restarted.profile == profile())
        #expect(try savedProfile(defaults) == profile())
        #expect(restarted.hasSavedCredentials)
        #expect(store.entry?.token == token)
        #expect(store.entry?.password == "synthetic-password")
        #expect(store.saves == 2)
    }

    @Test func deleteTOTPRemovesOnlySeedAndStopsReconnectAcrossRestart() throws {
        let suite = "VPNKeeperTests." + UUID().uuidString
        let defaults = try preferences(suite, mode: .automatic)
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = try TOTPToken.parse("otpauth://totp/test?secret=JBSWY3DPEHPK3PXP")
        let store = MemoryProfileStore(entry: VaultEntry(password: "synthetic-password", token: token))
        AutomaticReconnectState(defaults: defaults).resume()
        let model = KeeperModel(defaults: defaults, credentials: store, startServices: false)
        model.pendingToken = token
        defaults.set(true, forKey: "hasPendingImportedToken")
        model.deleteTOTP()
        #expect(store.entry?.token == nil)
        #expect(store.entry?.password == "synthetic-password")
        #expect(model.pendingToken == nil)
        #expect(!defaults.bool(forKey: "hasPendingImportedToken"))
        #expect(!model.keepConnected)
        #expect(model.otpMode == .manual)
        #expect(try savedProfile(defaults) == profile())
        let restarted = KeeperModel(defaults: defaults, credentials: store, startServices: false)
        #expect(restarted.otpMode == .manual)
        #expect(restarted.profile == profile())
        #expect(!restarted.keepConnected)
        #expect(restarted.hasSavedCredentials)
        try restarted.save()
        #expect(store.entry?.token == nil)
        #expect(store.entry?.password == "synthetic-password")
    }

    @Test func automaticSaveWithoutSeedDoesNotChangeSavedModeOrProfile() throws {
        let suite = "VPNKeeperTests." + UUID().uuidString
        let defaults = try preferences(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MemoryProfileStore(entry: VaultEntry(password: "synthetic-password"))
        let model = KeeperModel(defaults: defaults, credentials: store, startServices: false)
        model.otpMode = .automatic
        do {
            try model.save()
            Issue.record("Expected missing TOTP rejection")
        } catch {}
        #expect(defaults.string(forKey: "otpMode") == OTPMode.manual.rawValue)
        #expect(try savedProfile(defaults) == profile())
        #expect(store.entry?.password == "synthetic-password")
        #expect(store.saves == 0)
    }
}
