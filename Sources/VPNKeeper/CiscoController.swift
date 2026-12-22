import Foundation
import VPNCore

@MainActor
protocol CiscoCommandOperation: AnyObject {
    func run() async -> CLIResult
    func cancel()
    var mayHaveSentOTP: Bool { get async }
}

@MainActor
private final class InstalledCiscoOperation: CiscoCommandOperation {
    private let process: CLIProcess
    init(_ process: CLIProcess) { self.process = process }
    func run() async -> CLIResult { await process.run() }
    func cancel() { process.cancel() }
    var mayHaveSentOTP: Bool { get async { await process.mayHaveSentOTP } }
}

@MainActor
protocol CiscoController {
    var executable: URL? { get }
    func command(
        executable: URL, request: CLIProcess.Request, manualOTP: String?,
        onPhase: (@Sendable (CLIPhase) -> Void)?
    ) -> CiscoCommandOperation?
    func releaseConnectionControl() async -> Bool
}

@MainActor
struct InstalledCiscoController: CiscoController {
    var executable: URL? {
        KeeperModel.ciscoPaths.first(where: FileManager.default.isExecutableFile(atPath:)).map {
            URL(fileURLWithPath: $0)
        }
    }

    func command(
        executable: URL, request: CLIProcess.Request, manualOTP: String?,
        onPhase: (@Sendable (CLIPhase) -> Void)?
    ) -> CiscoCommandOperation? {
        guard CiscoTrust.isValid(executable) else { return nil }
        return InstalledCiscoOperation(
            CLIProcess(executable: executable, request: request, onPhase: onPhase, manualOTP: manualOTP))
    }

    func releaseConnectionControl() async -> Bool { await CiscoGUI.releaseConnectionControl() }
}
