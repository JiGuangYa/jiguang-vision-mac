// Ed25519 私钥只保存在本机登录钥匙串，不打印或写入文件。
// 备份位置：钥匙串访问 → 登录 → “JiGuang Vision update signing”。请备份到 1Password。
// 用法：swift scripts/update-signing.swift create-key | public-key | sign <文件>
// create-key 已有密钥时只打印公钥；其余命令缺少密钥时绝不自动创建。

import CryptoKit
import Foundation
import Security

let service = "JiGuang Vision update signing"
let account = "com.jiguang.visionmac"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("更新签名失败：\(message)\n".utf8))
    exit(1)
}

func baseQuery() -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account
    ]
}

func storedKey() -> Curve25519.Signing.PrivateKey? {
    var query = baseQuery()
    query[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess,
          let encoded = result as? Data,
          let seed = Data(base64Encoded: encoded),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
        fail("无法从登录钥匙串读取签名密钥 (\(status)).")
    }
    return key
}

func createKey() -> Curve25519.Signing.PrivateKey {
    let key = Curve25519.Signing.PrivateKey()
    var query = baseQuery()
    query[kSecAttrLabel as String] = service
    query[kSecAttrComment as String] = "公钥：\(key.publicKey.rawRepresentation.base64EncodedString())"
    query[kSecValueData as String] = key.rawRepresentation.base64EncodedData()
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { fail("无法将签名密钥保存到登录钥匙串 (\(status)).") }
    FileHandle.standardError.write(Data("已在登录钥匙串中创建新的签名密钥。\n".utf8))
    return key
}

func existingKey() -> Curve25519.Signing.PrivateKey {
    guard let key = storedKey() else {
        fail("登录钥匙串中没有签名密钥。请从备份恢复；新密钥无法用于已安装的应用。")
    }
    return key
}

let arguments = CommandLine.arguments.dropFirst()
switch arguments.first {
case "create-key":
    guard arguments.count == 1 else { fail("用法：create-key") }
    let key = storedKey() ?? createKey()
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "public-key":
    guard arguments.count == 1 else { fail("用法：public-key") }
    print(existingKey().publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard arguments.count == 2, let path = arguments.last else { fail("用法：sign <文件>") }
    let key = existingKey()
    guard let data = FileManager.default.contents(atPath: path) else { fail("无法读取文件：\(path)") }
    guard let signature = try? key.signature(for: data) else { fail("无法为更新包生成签名。") }
    guard key.publicKey.isValidSignature(signature, for: data) else { fail("新签名验证失败。") }
    print(signature.base64EncodedString())
default:
    fail("用法：update-signing.swift create-key | public-key | sign <文件>")
}
