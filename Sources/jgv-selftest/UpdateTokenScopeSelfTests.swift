import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runUpdateTokenScopeTests(into failures: inout [String]) {
        let allowed = [
            "https://api.github.com/repos/JiGuangYa/jiguang-vision-mac/releases/assets/1",
            "https://raw.githubusercontent.com/JiGuangYa/jiguang-vision-mac/main/appcast.xml",
            "HTTPS://API.GITHUB.COM:443/repos/x",
        ]
        let rejected = [
            "http://api.github.com/repos/x",
            "https://api.github.com.example.com/x",
            "https://example.com/JiGuang-Vision.zip",
            "https://objects.githubusercontent.com/x",
            "https://api.github.com:8443/x",
            "https://user@api.github.com/x",
            "file:///tmp/appcast.xml",
        ]
        check(
            allowed.allSatisfy { UpdateTokenScope.allowsToken(for: URL(string: $0)) }
                && !rejected.contains { UpdateTokenScope.allowsToken(for: URL(string: $0)) }
                && !UpdateTokenScope.allowsToken(for: nil),
            "更新令牌只发往 HTTPS 的 GitHub 更新地址",
            into: &failures
        )
    }
}
