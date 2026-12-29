import AppKit
import Foundation
import JiGuangVisionCore
import Security

@MainActor
final class UpdateController: ObservableObject {
    typealias Phase = UpdateSessionState.Phase

    @Published private var state = UpdateSessionState()
    private(set) var phase: Phase {
        get { state.phase }
        set { state.phase = newValue }
    }
    // A newer offer can coexist with a previously verified build until it too passes verification.
    @Published private(set) var readyUpdate: StagedUpdate? {
        didSet { needsPassword = readyUpdate != nil && !UpdateInstaller.canReplaceWithoutAuthorization(appURL) }
    }
    var isBannerDismissed: Bool {
        get { state.isBannerDismissed }
        set { state.isBannerDismissed = newValue }
    }
    @Published private var window: UpdateWindow?
    private(set) var needsPassword = false

    let appURL: URL
    let currentVersion: String
    private let bundleIdentifier: String?
    private let currentBuild: Int?
    private let feedURL: URL
    private let updatesDirectory: URL
    private let environment: [String: String]
    private let defaults: UserDefaults
    private static let skippedBuildKey = "SkippedUpdateBuild"
    private var skippedBuild: Int? { defaults.object(forKey: Self.skippedBuildKey) as? Int }
    private let session = URLSession(configuration: .ephemeral)
    private weak var model: AppModel?
    private var periodicCheck: Task<Void, Never>?
    private var manifestTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var activeTransfer: URLSessionDownloadTask?

    init(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        appURL = bundle.bundleURL
        bundleIdentifier = bundle.bundleIdentifier
        currentVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "开发版"
        currentBuild = (bundle.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init)
        environment = ProcessInfo.processInfo.environment
        self.defaults = defaults
        feedURL = Self.feedOverride(in: defaults) ?? UpdateConfiguration.feedURL
        updatesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundle.bundleIdentifier ?? "com.jiguang.visionmac", isDirectory: true)
            .appendingPathComponent("Updates", isDirectory: true)
    }

    var isEnabled: Bool {
        appURL.pathExtension == "app" && bundleIdentifier != nil && currentBuild != nil
            && environment["JGV_UI_SMOKE_TEST_ROOT"] == nil && environment["JGV_DISABLE_UPDATES"] != "1"
    }

    var isWindowVisible: Bool { window != nil }

    var isActivelyUpdating: Bool { state.isActivelyUpdating }

    func start(model: AppModel) {
        self.model = model
        guard isEnabled, model.processInstanceLease.isHeld, periodicCheck == nil else { return }
        try? FileManager.default.removeItem(at: updatesDirectory)
        if UpdateInstaller.canUpdate(appURL) {
            try? FileManager.default.removeItem(at: UpdateInstaller.swapURL(for: appURL))
        }
        periodicCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                self?.check(userInitiated: false)
                try? await Task.sleep(for: UpdateConfiguration.checkInterval)
            }
        }
    }

    func checkForUpdates() {
        check(userInitiated: true)
    }

    private func check(userInitiated: Bool) {
        guard isEnabled, model?.processInstanceLease.isHeld == true, let currentBuild else { return }
        if userInitiated {
            let action = state.manualCheck(skippedBuild: skippedBuild)
            showWindow()
            if action == .showCurrent {
                // Reopening a banner takes priority over a periodic check for a newer build.
                if phase != .checking { cancelCheck() }
                return
            }
        } else if isWindowVisible || isActivelyUpdating {
            return
        }

        // A manual check can take over a pending automatic request.
        guard manifestTask == nil else { return }
        guard UpdateInstaller.canUpdate(appURL) else {
            if userInitiated { phase = .cannotUpdateInPlace }
            return
        }
        manifestTask = Task {
            defer { if !Task.isCancelled { manifestTask = nil } }
            do {
                try Task.checkCancellation()
                let manifest = try await Self.fetchManifest(at: feedURL, session: session)
                try Task.checkCancellation()
                let decision = UpdatePromptDecision.decide(
                    manifest: manifest, currentBuild: currentBuild, readyBuild: readyUpdate?.manifest.build,
                    skippedBuild: skippedBuild, deferredBuild: state.deferredBuild, userInitiated: phase == .checking
                )
                switch decision {
                case .ignore: break
                case .upToDate: phase = .upToDate(version: currentVersion)
                case .presentReady:
                    if let readyUpdate { phase = .ready(readyUpdate) }
                case .promptAvailable(let manifest):
                    phase = .available(manifest)
                    isBannerDismissed = false
                    showWindow()
                }
            } catch {
                guard !Task.isCancelled, phase == .checking else { return }
                phase = .failed(manifest: nil, message: Self.failureMessage(error))
            }
        }
    }

    nonisolated private static func fetchManifest(at url: URL, session: URLSession) async throws -> UpdateManifest {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        try UpdateDownloadDelegate.checkStatus(of: response)
        let limit = UpdateManifest.maximumFeedBytes
        guard response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.badServerResponse) }
            if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            data.append(byte)
        }
        return try UpdateManifest.decodeFeed(data, relativeTo: url)
    }

    private func showWindow() {
        guard isEnabled, let model else { return }
        if window == nil { window = UpdateWindow(controller: self, model: model) }
        window?.present()
    }

    private func cancelCheck() {
        manifestTask?.cancel()
        manifestTask = nil
    }

    func skipAvailableVersion() {
        guard let build = state.skip(ready: readyUpdate) else { return }
        defaults.set(build, forKey: Self.skippedBuildKey)
        window?.close()
    }

    func deferUpdate() {
        window?.close()
    }

    // The title bar, Escape and the footer buttons share the same dismissal rules.
    func windowWillClose(_ closing: UpdateWindow) {
        guard window === closing else { return }
        window = nil
        if phase == .checking { cancelCheck() }
        state.close(ready: readyUpdate)
    }

    func startDownload() {
        guard case .available = phase, isEnabled, model?.processInstanceLease.isHeld == true,
              let bundleIdentifier, let currentBuild else { return }
        guard UpdateInstaller.canUpdate(appURL) else { phase = .cannotUpdateInPlace; return }
        guard let request = state.beginDownload() else { return }
        let manifest = request.manifest
        cancelCheck()
        downloadTask = Task {
            defer { if !Task.isCancelled { downloadTask = nil } }
            // A cancelled attempt may still be unwinding inside ditto when the user retries.
            let directory = updatesDirectory.appendingPathComponent("\(manifest.build)-\(request.id.uuidString)")
            let archive = directory.appendingPathExtension("zip")
            defer { try? FileManager.default.removeItem(at: archive) }
            do {
                try Task.checkCancellation()
                let team = try Self.currentTeamIdentifier()
                try await download(request, to: archive)
                try Task.checkCancellation()
                guard state.prepare(request) else { throw CancellationError() }
                let staging = Task.detached(priority: .utility) {
                    try UpdateInstaller.stage(
                        archive: archive, manifest: manifest, into: directory,
                        bundleIdentifier: bundleIdentifier, currentBuild: currentBuild, requiredTeamIdentifier: team
                    )
                }
                let update = try await withTaskCancellationHandler {
                    try await staging.value
                } onCancel: {
                    staging.cancel()
                }
                try Task.checkCancellation()
                guard state.finish(update, for: request) else { throw CancellationError() }
                if let previous = readyUpdate {
                    try? FileManager.default.removeItem(at: previous.bundleURL.deletingLastPathComponent())
                }
                readyUpdate = update
                showWindow()
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                    userInfo: [.announcement: "JiGuang Vision \(manifest.version) 已就绪，可以重启并更新。",
                               .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            } catch {
                try? FileManager.default.removeItem(at: directory)
                guard !Task.isCancelled, state.fail(request, message: Self.failureMessage(error)) else { return }
                showWindow()
            }
        }
    }

    func cancelDownload() {
        guard state.cancelDownload() else { return }
        stopDownload()
        window?.close()
    }

    private func stopDownload() {
        downloadTask?.cancel()
        activeTransfer?.cancel()
        activeTransfer = nil
        downloadTask = nil
    }

    private func download(_ request: UpdateSessionState.Download, to archive: URL) async throws {
        let manifest = request.manifest
        guard let url = manifest.archiveURL(relativeTo: feedURL) else { throw UpdateInstaller.UpdateError.invalidArchive }
        try FileManager.default.createDirectory(at: updatesDirectory, withIntermediateDirectories: true)
        var attempt = 1
        var resumeData: Data?
        while true {
            try Task.checkCancellation()
            let transfer: URLSessionDownloadTask
            if let resumeData {
                transfer = session.downloadTask(withResumeData: resumeData)
            } else {
                transfer = session.downloadTask(with: URLRequest(url: url, timeoutInterval: 60))
            }
            do {
                try await run(transfer, request: request, archive: archive, resuming: resumeData != nil)
                return
            } catch {
                try Task.checkCancellation()
                let status = (transfer.response as? HTTPURLResponse)?.statusCode
                guard let retry = UpdateDownloadPolicy.retry(
                    after: error, attempt: attempt, resuming: resumeData != nil, status: status
                ), case .downloading(_, let progress) = phase else { throw error }
                resumeData = retry.resumeData
                attempt += 1
                // A Mac can sleep through the entire backoff.
                let deadline = ContinuousClock.now.advanced(by: retry.delay)
                while true {
                    let seconds = UpdateDownloadPolicy.secondsUntilRetry(deadline: deadline, now: .now)
                    guard seconds > 0 else { break }
                    guard state.report(UpdateDownloadProgress(
                        bytesWritten: progress.bytesWritten, expectedBytes: progress.totalBytes,
                        retryAttempt: attempt, retryDelaySeconds: seconds
                    ), for: request) else { throw CancellationError() }
                    try await Task.sleep(until: deadline.advanced(by: .seconds(1 - seconds)), clock: .continuous)
                    try Task.checkCancellation()
                }
                guard state.report(UpdateDownloadProgress(
                    bytesWritten: resumeData == nil ? 0 : progress.bytesWritten, expectedBytes: progress.totalBytes
                ), for: request) else { throw CancellationError() }
            }
        }
    }

    private func run(
        _ transfer: URLSessionDownloadTask, request: UpdateSessionState.Download, archive: URL, resuming: Bool
    ) async throws {
        try Task.checkCancellation()
        activeTransfer = transfer
        defer { if activeTransfer === transfer { activeTransfer = nil } }
        try await withCheckedThrowingContinuation { continuation in
            transfer.delegate = UpdateDownloadDelegate(
                destination: archive, manifestLength: request.manifest.length, resuming: resuming, completion: continuation
            ) { [weak self, weak transfer] progress in
                guard let self, let transfer, self.activeTransfer === transfer else { return }
                self.state.report(progress, for: request)
            }
            transfer.resume()
        }
    }

    func retry() {
        guard case .failed(let manifest, _) = phase else { return }
        guard let manifest else { checkForUpdates(); return }
        if let update = readyUpdate, update.manifest == manifest {
            phase = .ready(update)
            restartToUpdate()
        } else {
            phase = .available(manifest)
            startDownload()
        }
    }

    func restartToUpdate() {
        guard isEnabled, let update = readyUpdate, phase == .ready(update) else { return }
        cancelCheck()
        guard UpdateInstaller.canUpdate(appURL) else {
            phase = .cannotUpdateInPlace
            showWindow()
            return
        }
        guard model?.canRestartForUpdate == true else {
            showWindow()
            return
        }
        phase = .installing(update)
        showWindow()
        // Let the panel redraw before the synchronous swap or system password prompt.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.phase == .installing(update) else { return }
            guard self.model?.canRestartForUpdate == true else { self.phase = .ready(update); return }
            self.install(update)
        }
    }

    private func install(_ update: StagedUpdate) {
        do {
            if UpdateInstaller.canReplaceWithoutAuthorization(appURL) {
                try UpdateInstaller.install(update, replacing: appURL)
            } else {
                try UpdateInstaller.installWithAdministratorPrivileges(update, replacing: appURL)
            }
            readyUpdate = nil
            try UpdateInstaller.relaunch(appURL)
            NSApp.terminate(nil)
        } catch is CancellationError {
            phase = .ready(update)
        } catch {
            readyUpdate = update.readyAfterInstallFailure
            phase = .failed(manifest: update.manifest, message: error.localizedDescription)
            showWindow()
        }
    }

    func installReadyUpdateOnQuit() {
        periodicCheck?.cancel()
        cancelCheck()
        stopDownload()
        guard isEnabled, model?.processInstanceLease.isHeld == true,
              UpdateInstaller.canUpdate(appURL), let update = readyUpdate,
              phase != .installing(update), UpdateInstaller.canReplaceWithoutAuthorization(appURL) else { return }
        readyUpdate = nil
        try? UpdateInstaller.install(update, replacing: appURL)
    }

    private static func failureMessage(_ error: Error) -> String {
        if let error = error as? UpdateInstaller.UpdateError { return error.localizedDescription }
        if error is DecodingError { return "无法读取更新信息，请稍后重试。" }
        if let error = error as? URLError {
            switch error.code {
            case .badServerResponse: return "更新服务器返回了无效响应，请稍后重试。"
            case .cannotCreateFile, .cannotWriteToFile, .cannotMoveFile: return "无法保存更新包，请检查可用空间和文件权限。"
            default: return "无法连接更新服务器，请检查网络后重试。"
            }
        }
        return "无法准备更新，请检查可用空间和文件权限后重试。"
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
