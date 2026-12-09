import CryptoKit
import Foundation

// Подпись архивов обновления (Ed25519).
//   swift Scripts/UpdateSign.swift keygen PRIVATE_KEY_FILE   — новый ключ; печатает открытый ключ
//   swift Scripts/UpdateSign.swift sign ARCHIVE             — ключ из VPNKEEPER_UPDATE_KEY, пишет ARCHIVE.sig
// Закрытый ключ хранится только в секрете CI и в резервной копии владельца; в репозиторий попадает открытый.

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments.dropFirst()
switch (arguments.first, arguments.dropFirst().first) {
case ("keygen", let path?):
    guard !FileManager.default.fileExists(atPath: path) else { fail("Refusing to overwrite \(path)") }
    let key = Curve25519.Signing.PrivateKey()
    let created = FileManager.default.createFile(
        atPath: path, contents: Data(key.rawRepresentation.base64EncodedString().utf8),
        attributes: [.posixPermissions: 0o600])
    guard created else { fail("Cannot write \(path)") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case ("sign", let path?):
    guard let encoded = ProcessInfo.processInfo.environment["VPNKEEPER_UPDATE_KEY"],
        let raw = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
        let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw)
    else { fail("VPNKEEPER_UPDATE_KEY is missing or invalid") }
    guard let archive = FileManager.default.contents(atPath: path) else { fail("Cannot read \(path)") }
    do {
        let signature = try key.signature(for: archive).base64EncodedString()
        try Data((signature + "\n").utf8).write(to: URL(fileURLWithPath: path + ".sig"))
    } catch { fail("Cannot sign \(path): \(error)") }
    print("Signed: \(path).sig")
default:
    fail("Usage: UpdateSign.swift keygen PRIVATE_KEY_FILE | sign ARCHIVE")
}
