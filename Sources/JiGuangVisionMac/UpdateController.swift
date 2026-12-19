import AppKit
import Foundation
import JiGuangVisionCore
import Security

@MainActor
final class UpdateController: ObservableObject {
    @Published private(set) var isChecking = false
    @Published private(set) var readyUpdate: StagedUpdate? {
        didSet { needsPassword = readyUpdate != nil && !UpdateInstaller.canReplaceWithoutAuthorization(appURL) }
    }
    @Published var isBannerDismissed = false
    private(set) var needsPassword = false

    let appURL: URL
    let currentVersion: String
    private let bundleIdentifier: String?
    private let currentBuild: Int?
    private let feedURL: URL
    private let updatesDirectory: URL
    private let environment: [String: String]
    private let session = URLSession(configuration: .ephemeral)
    private weak var model: AppModel?
    private var periodicCheck: Task<Void, Never>?

    init(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        appURL = bundle.bundleURL
        bundleIdentifier = bundle.bundleIdentifier
        currentVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版"
        currentBuild = (bundle.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init)
        environment = ProcessInfo.processInfo.environment
        feedURL = Self.feedOverride(in: defaults) ?? UpdateConfiguration.feedURL
        updatesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundle.bundleIdentifier ?? "com.jiguang.visionmac", isDirectory: true)
            .appendingPathComponent("Updates", isDirectory: true)
    }

    var isEnabled: Bool {
        appURL.pathExtension == "app" && bundleIdentifier != nil && currentBuild != nil
            && environment["JGV_UI_SMOKE_TEST_ROOT"] == nil && environment["JGV_DISABLE_UPDATES"] != "1"
    }

    func start(model: AppModel) {
        self.model = model
        guard isEnabled, model.processInstanceLease.isHeld, periodicCheck == nil else { return }
        // A previous staged build was not installed; fetch and verify it again.
        try? FileManager.default.removeItem(at: updatesDirectory)
        if UpdateInstaller.canUpdate(appURL) {
            try? FileManager.default.removeItem(at: UpdateInstaller.swapURL(for: appURL))
        }
        periodicCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                await self?.check(userInitiated: false)
                try? await Task.sleep(for: UpdateConfiguration.checkInterval)
            }
        }
    }

    func checkForUpdates() {
        Task { await check(userInitiated: true) }
    }

    func restartToUpdate() {
        guard isEnabled, UpdateInstaller.canUpdate(appURL), let update = readyUpdate else { return }
        guard model?.canRestartForUpdate == true else {
            UpdateAlerts.showBusy()
            return
        }
        do {
            if !UpdateInstaller.canReplaceWithoutAuthorization(appURL) {
                try UpdateInstaller.installWithAdministratorPrivileges(update, replacing: appURL)
            } else {
                try UpdateInstaller.install(update, replacing: appURL)
            }
            readyUpdate = nil
            try UpdateInstaller.relaunch(appURL)
            NSApp.terminate(nil)
        } catch {
            if readyUpdate == update { readyUpdate = update.readyAfterInstallFailure }
            if error is CancellationError { return }
            UpdateAlerts.showFailure(error)
        }
    }

    func installReadyUpdateOnQuit() {
        periodicCheck?.cancel()
        guard isEnabled, model?.processInstanceLease.isHeld == true,
              UpdateInstaller.canUpdate(appURL), let update = readyUpdate,
              UpdateInstaller.canReplaceWithoutAuthorization(appURL) else { return }
        readyUpdate = nil
        try? UpdateInstaller.install(update, replacing: appURL)
    }

    private func check(userInitiated: Bool) async {
        guard isEnabled, model?.processInstanceLease.isHeld == true, !isChecking,
              let bundleIdentifier, let currentBuild else { return }
        guard UpdateInstaller.canUpdate(appURL) else {
            if userInitiated { UpdateAlerts.showMoveToApplications() }
            return
        }
        isChecking = true
        defer { isChecking = false }
        do {
            let manifest = try await fetchManifest()
            let newestBuild = max(currentBuild, readyUpdate?.manifest.build ?? 0)
            guard manifest.build > newestBuild, manifest.runsOnThisSystem else {
                if userInitiated {
                    if let readyUpdate { offerRestart(for: readyUpdate) }
                    else { UpdateAlerts.showUpToDate(version: currentVersion) }
                }
                return
            }
            let requiredTeamIdentifier = try Self.currentTeamIdentifier()
            let archive = try await download(manifest)
            let directory = updatesDirectory.appendingPathComponent(String(manifest.build), isDirectory: true)
            let update = try await Task.detached(priority: .utility) {
                defer { try? FileManager.default.removeItem(at: archive) }
                return try UpdateInstaller.stage(
                    archive: archive, manifest: manifest, into: directory,
                    bundleIdentifier: bundleIdentifier, currentBuild: currentBuild,
                    requiredTeamIdentifier: requiredTeamIdentifier
                )
            }.value
            if let previous = readyUpdate {
                try? FileManager.default.removeItem(at: previous.bundleURL.deletingLastPathComponent())
            }
            readyUpdate = update
            isBannerDismissed = false
            if userInitiated { offerRestart(for: update) }
            else {
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                    userInfo: [.announcement: "JiGuang Vision \(update.manifest.version) 已下载",
                               .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
        } catch {
            if userInitiated { UpdateAlerts.showFailure(error) }
        }
    }

    private func offerRestart(for update: StagedUpdate) {
        let needsPassword = !UpdateInstaller.canReplaceWithoutAuthorization(appURL)
        if UpdateAlerts.confirmRestart(for: update, needsPassword: needsPassword) { restartToUpdate() }
    }

    private func fetchManifest() async throws -> UpdateManifest {
        let request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await session.data(for: request)
        try Self.checkStatus(of: response)
        return try JSONDecoder().decode(UpdateManifest.self, from: data)
    }

    private func download(_ manifest: UpdateManifest) async throws -> URL {
        guard let url = manifest.archiveURL(relativeTo: feedURL) else { throw UpdateInstaller.UpdateError.invalidArchive }
        var attempt = 1
        var resumeData: Data?
        while true {
            try Task.checkCancellation()
            let temporaryURL: URL
            let response: URLResponse
            do {
                if let resumeData {
                    (temporaryURL, response) = try await session.download(resumeFrom: resumeData)
                } else {
                    (temporaryURL, response) = try await session.download(for: URLRequest(url: url, timeoutInterval: 60))
                }
            } catch {
                guard UpdateDownloadPolicy.isRetryable(error),
                      let delay = UpdateDownloadPolicy.retryDelay(afterAttempt: attempt) else { throw error }
                resumeData = (error as? URLError)?.downloadTaskResumeData
                try await Task.sleep(for: delay)
                attempt += 1
                continue
            }
            defer { try? FileManager.default.removeItem(at: temporaryURL) }
            try Self.checkStatus(of: response, resuming: resumeData != nil)
            try FileManager.default.createDirectory(at: updatesDirectory, withIntermediateDirectories: true)
            let archive = updatesDirectory.appendingPathComponent(manifest.archive)
            try? FileManager.default.removeItem(at: archive)
            try FileManager.default.moveItem(at: temporaryURL, to: archive)
            return archive
        }
    }

    private static func checkStatus(of response: URLResponse, resuming: Bool = false) throws {
        guard let response = response as? HTTPURLResponse,
              UpdateDownloadPolicy.acceptsStatusCode(response.statusCode, resuming: resuming) else {
            throw URLError(.badServerResponse)
        }
    }

    private static func currentTeamIdentifier() throws -> String? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else {
            throw UpdateInstaller.UpdateError.installFailed("无法读取当前应用的代码签名。")
        }
        return (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    // Only command-line arguments can override the feed; stored preferences cannot.
    private static func feedOverride(in defaults: UserDefaults) -> URL? {
        guard let value = defaults.volatileDomain(forName: UserDefaults.argumentDomain)["UpdateFeedURL"] as? String,
              let url = URL(string: value), url.host != nil,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1"].contains(url.host)) else {
            return nil
        }
        return url
    }
}
