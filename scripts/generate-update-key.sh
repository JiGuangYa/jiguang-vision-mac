#!/bin/bash
set -euo pipefail

account="${1:-com.jiguang.visionmac.ed25519}"

swift - "$account" <<'SWIFT'
import CryptoKit
import Foundation
import Security

let account = CommandLine.arguments[1]
let service = "https://sparkle-project.org"

func commonQuery() -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecAttrProtocol as String: kSecAttrProtocolSSH,
    ]
}

func storedSeed() throws -> Data? {
    var result: CFTypeRef?
    var query = commonQuery()
    query[kSecReturnData as String] = kCFBooleanTrue
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess,
          let encoded = result as? Data,
          let seed = Data(base64Encoded: encoded),
          seed.count == 32 else {
        throw NSError(
            domain: NSOSStatusErrorDomain,
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: "无法读取有效的 Sparkle Ed25519 私钥"]
        )
    }
    return seed
}

let seed: Data
if let existing = try storedSeed() {
    seed = existing
} else {
    let privateKey = Curve25519.Signing.PrivateKey()
    seed = privateKey.rawRepresentation
    let publicKey = privateKey.publicKey.rawRepresentation.base64EncodedString()
    var query = commonQuery()
    query[kSecAttrIsSensitive as String] = kCFBooleanTrue
    query[kSecAttrIsPermanent as String] = kCFBooleanTrue
    query[kSecAttrLabel as String] = "Private key for signing JiGuang Vision Mac updates"
    query[kSecAttrDescription as String] = "Sparkle Ed25519 private key"
    query[kSecAttrComment as String] = "SUPublicEDKey: \(publicKey)"
    query[kSecValueData as String] = seed.base64EncodedData()
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}

let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
print(privateKey.publicKey.rawRepresentation.base64EncodedString())
SWIFT
