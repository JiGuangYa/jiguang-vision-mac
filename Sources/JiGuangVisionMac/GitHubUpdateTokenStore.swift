import Foundation
import Security

struct GitHubUpdateTokenStore {
    private let service = "com.jiguang.visionmac.updates"
    private let account = "github-release-token"

    func token() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = result as? Data,
              let storedToken = String(data: data, encoding: .utf8) else {
            throw KeychainError(status: status)
        }
        let trimmedToken = storedToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedToken.isEmpty ? nil : trimmedToken
    }

    func save(_ token: String) throws {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            try remove()
            return
        }
        guard let data = trimmedToken.data(using: .utf8) else {
            throw KeychainError.invalidTokenEncoding
        }
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // The item lives in the login keychain: Developer ID builds have no
        // keychain access group, which the data protection keychain needs.
        // That keychain ignores kSecAttrAccessible, and its items are local
        // to this Mac and readable without a prompt only by this app.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: "JiGuang Vision GitHub update token",
            kSecAttrDescription as String: "Read-only token for private update downloads",
        ]
        let status = SecItemUpdate(lookup as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = lookup
            item.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    func remove() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError(status: status)
        }
    }
}

private enum KeychainError: LocalizedError {
    case invalidTokenEncoding
    case status(OSStatus)

    init(status: OSStatus) {
        self = .status(status)
    }

    var errorDescription: String? {
        switch self {
        case .invalidTokenEncoding:
            return "令牌编码无效。"
        case let .status(status):
            let detail = SecCopyErrorMessageString(status, nil) as String? ?? "未知钥匙串错误"
            return "无法访问 macOS 钥匙串（\(detail)，\(status)）。"
        }
    }
}
