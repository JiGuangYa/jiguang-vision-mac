import Combine
import Foundation
import JiGuangVisionCore
import Sparkle

@MainActor
final class UpdateController: ObservableObject {
    private let tokenStore: GitHubUpdateTokenStore
    private let standardController: SPUStandardUpdaterController
    private let requestPolicy: UpdateRequestPolicy

    @Published private(set) var hasGitHubToken = false
    /// Mirrors Sparkle's KVO-observable flag so the menu item and settings
    /// button re-enable when a check finishes, not on an unrelated refresh.
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var tokenStatusMessage: String?
    @Published private var settingsRevision = 0

    init(tokenStore: GitHubUpdateTokenStore = GitHubUpdateTokenStore()) {
        self.tokenStore = tokenStore
        let requestPolicy = UpdateRequestPolicy()
        self.requestPolicy = requestPolicy
        standardController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: requestPolicy,
            userDriverDelegate: nil
        )
        reloadAuthorizationHeader()
        standardController.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .assign(to: &$canCheckForUpdates)
        standardController.startUpdater()
    }

    var automaticallyChecksForUpdates: Bool {
        standardController.updater.automaticallyChecksForUpdates
    }

    var automaticallyDownloadsUpdates: Bool {
        standardController.updater.automaticallyDownloadsUpdates
    }

    var allowsAutomaticDownloads: Bool {
        standardController.updater.allowsAutomaticUpdates
    }

    func checkForUpdates() {
        standardController.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        standardController.updater.automaticallyChecksForUpdates = enabled
        settingsRevision &+= 1
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        standardController.updater.automaticallyDownloadsUpdates = enabled
        settingsRevision &+= 1
    }

    func refreshSettings() {
        reloadAuthorizationHeader()
        settingsRevision &+= 1
    }

    @discardableResult
    func saveGitHubToken(_ token: String) -> Bool {
        do {
            try tokenStore.save(token)
            reloadAuthorizationHeader()
            tokenStatusMessage = hasGitHubToken ? "访问令牌已安全保存到 macOS 钥匙串。" : "未保存令牌。"
            return hasGitHubToken
        } catch {
            tokenStatusMessage = error.localizedDescription
            return false
        }
    }

    func removeGitHubToken() {
        do {
            try tokenStore.remove()
            reloadAuthorizationHeader()
            tokenStatusMessage = "已从 macOS 钥匙串移除访问令牌。"
        } catch {
            tokenStatusMessage = error.localizedDescription
        }
    }

    private func reloadAuthorizationHeader() {
        do {
            if let token = try tokenStore.token() {
                standardController.updater.httpHeaders = [
                    "Accept": "application/octet-stream",
                    "Authorization": "Bearer \(token)",
                ]
                hasGitHubToken = true
            } else {
                standardController.updater.httpHeaders = ["Accept": "application/octet-stream"]
                hasGitHubToken = false
            }
        } catch {
            standardController.updater.httpHeaders = ["Accept": "application/octet-stream"]
            hasGitHubToken = false
            tokenStatusMessage = error.localizedDescription
        }
    }
}

/// Keeps the GitHub token on GitHub. Sparkle sends `httpHeaders` with the
/// feed, update and release-notes requests. The feed URL is fixed in
/// Info.plist, but the other two come from the appcast, so the token is
/// removed from an update download outside GitHub and release notes
/// outside GitHub are not fetched while a token is set.
@MainActor
final class UpdateRequestPolicy: NSObject, SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        if !UpdateTokenScope.allowsToken(for: request.url) {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
    }

    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool {
        guard updater.httpHeaders?["Authorization"] != nil, let url = updateItem.releaseNotesURL else { return true }
        return UpdateTokenScope.allowsToken(for: url)
    }
}
