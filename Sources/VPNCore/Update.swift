import CryptoKit
import Foundation

/// Версия вида 1.2.3: релизы VPN Keeper нумеруются только так.
public struct AppVersion: Comparable, CustomStringConvertible, Equatable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init?(_ text: String) {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") { value.removeFirst() }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let major = parts[0], let minor = parts[1], let patch = parts[2],
            major >= 0, minor >= 0, patch >= 0
        else { return nil }
        (self.major, self.minor, self.patch) = (major, minor, patch)
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// Последний релиз на GitHub и файлы обновления для этой архитектуры.
public struct UpdateRelease: Equatable {
    public let version: AppVersion
    public let archive: URL
    public let signature: URL
    public let notes: String

    struct Payload: Decodable {
        struct Asset: Decodable {
            let name: String
            let url: URL
            enum CodingKeys: String, CodingKey {
                case name
                case url = "browser_download_url"
            }
        }
        let tag: String
        let draft: Bool?
        let prerelease: Bool?
        let body: String?
        let assets: [Asset]
        enum CodingKeys: String, CodingKey {
            case tag = "tag_name"
            case draft, prerelease, body, assets
        }
    }

    /// Загрузка только по HTTPS; HTTP — лишь с этого же компьютера (проверка обновления локальным сервером).
    public static func isAllowed(_ url: URL) -> Bool {
        url.scheme == "https" || (url.scheme == "http" && url.host == "127.0.0.1")
    }

    /// Разбирает ответ `GET /repos/{owner}/{repo}/releases/latest`. Нет нужных файлов — обновления нет.
    public static func parse(_ data: Data, architecture: String) throws -> UpdateRelease? {
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard payload.draft != true, payload.prerelease != true, let version = AppVersion(payload.tag) else {
            return nil
        }
        let name = "VPN-Keeper-\(version)-\(architecture).zip"
        guard let archive = payload.assets.first(where: { $0.name == name }),
            let signature = payload.assets.first(where: { $0.name == name + ".sig" }),
            isAllowed(archive.url), isAllowed(signature.url)
        else { return nil }
        return UpdateRelease(
            version: version, archive: archive.url, signature: signature.url,
            notes: payload.body ?? "")
    }
}

/// Подпись архива обновления: Ed25519, открытый ключ зашит в приложение, закрытый есть только у сборки релизов.
public enum UpdateSignature {
    public static func isValid(archive: Data, signature: Data, publicKey: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKey.trimmingCharacters(in: .whitespacesAndNewlines)),
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
            let text = String(data: signature, encoding: .utf8),
            let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return false }
        return key.isValidSignature(raw, for: archive)
    }

    public static func sign(archive: Data, privateKey: String) throws -> String {
        guard let keyData = Data(base64Encoded: privateKey.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw KeeperError("Закрытый ключ обновлений повреждён.")
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
        return try key.signature(for: archive).base64EncodedString()
    }
}
