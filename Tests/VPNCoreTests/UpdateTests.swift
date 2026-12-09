import CryptoKit
import Foundation
import Testing

@testable import VPNCore

struct UpdateTests {
    @Test func testVersionsCompareNumerically() {
        checkTrue(AppVersion("1.2.10")! > AppVersion("1.2.9")!)
        checkTrue(AppVersion("v1.3.0")! > AppVersion("1.2.99")!)
        checkEqual(AppVersion("1.2.2"), AppVersion("v1.2.2"))
        checkNil(AppVersion("1.2"))
        checkNil(AppVersion("1.2.x"))
    }

    private func release(tag: String, assets: [String], prerelease: Bool = false) -> Data {
        let list = assets.map {
            #"{"name":"\#($0)","browser_download_url":"https://github.com/o/r/releases/download/\#(tag)/\#($0)"}"#
        }
        return Data(
            #"{"tag_name":"\#(tag)","draft":false,"prerelease":\#(prerelease),"body":"notes","assets":[\#(list.joined(separator: ","))]}"#
                .utf8)
    }

    @Test func testParsePicksSignedArchiveForArchitecture() throws {
        let data = release(
            tag: "v1.3.0",
            assets: [
                "VPN-Keeper-1.3.0-arm64.zip", "VPN-Keeper-1.3.0-arm64.zip.sig", "VPN-Keeper-1.3.0-x86_64.zip",
            ])
        let arm = try UpdateRelease.parse(data, architecture: "arm64")
        checkEqual(arm?.version, AppVersion("1.3.0"))
        checkEqual(arm?.archive.lastPathComponent, "VPN-Keeper-1.3.0-arm64.zip")
        // Без подписи для своей архитектуры обновления нет.
        checkNil(try UpdateRelease.parse(data, architecture: "x86_64"))
        let beta = release(
            tag: "v1.4.0", assets: ["VPN-Keeper-1.4.0-arm64.zip", "VPN-Keeper-1.4.0-arm64.zip.sig"], prerelease: true)
        checkNil(try UpdateRelease.parse(beta, architecture: "arm64"))
    }

    @Test func testSignatureAcceptsOnlyTheReleaseKey() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let archive = Data("zip bytes".utf8)
        let signature = Data(
            try UpdateSignature.sign(archive: archive, privateKey: key.rawRepresentation.base64EncodedString()).utf8)
        checkTrue(UpdateSignature.isValid(archive: archive, signature: signature, publicKey: publicKey))
        checkFalse(UpdateSignature.isValid(archive: Data("tampered".utf8), signature: signature, publicKey: publicKey))
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        checkFalse(UpdateSignature.isValid(archive: archive, signature: signature, publicKey: other))
        checkFalse(UpdateSignature.isValid(archive: archive, signature: Data("garbage".utf8), publicKey: publicKey))
    }
}
