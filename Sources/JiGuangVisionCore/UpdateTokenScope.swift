import Foundation

/// Where the private-repository GitHub token may be sent: the appcast on
/// raw.githubusercontent.com and release assets on api.github.com, over
/// HTTPS on the default port.
public enum UpdateTokenScope {
    public static let hosts: Set<String> = ["api.github.com", "raw.githubusercontent.com"]

    public static func allowsToken(for url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return hosts.contains(host)
    }
}
