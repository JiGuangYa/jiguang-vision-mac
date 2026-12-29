import AppKit
import Foundation
import JiGuangVisionCore
import Security

@MainActor
final class UpdateController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case checking
        case available(UpdateManifest)
        case downloading(UpdateManifest, UpdateDownloadProgress)
        case preparing(UpdateManifest)
        case ready(StagedUpdate)
        case installing(StagedUpdate)
        case upToDate(version: String)
        case cannotUpdateInPlace
        case failed(manifest: UpdateManifest?, message: String)
    }

    @Published private(set) var phase: Phase = .idle
    // A newer offer can coexist with a previously verified build until it too passes verification.
    @Published private(set) var readyUpdate: StagedUpdate? {
        didSet { needsPassword = readyUpdate != nil && !UpdateInstaller.canReplaceWithoutAuthorization(appURL) }
    }
    @Published var isBannerDismissed = false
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
    private var deferredBuild: Int?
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

    var isActivelyUpdating: Bool {
        switch phase {
        case .downloading, .preparing, .installing: true
        default: false
        }
    }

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
            switch phase {
            case .checking, .available, .downloading, .preparing, .ready, .installing:
                // Reopening a banner takes priority over a periodic check for a newer build.
                if phase != .checking { cancelCheck() }
                showWindow()
                return
            default:
                phase = .checking
                showWindow()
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
                let request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                let (data, response) = try await session.data(for: request)
                try Task.checkCancellation()
                try UpdateDownloadDelegate.checkStatus(of: response)
                let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
                let decision = UpdatePromptDecision.decide(
                    manifest: manifest, currentBuild: currentBuild, readyBuild: readyUpdate?.manifest.build,
                    skippedBuild: defaults.object(forKey: Self.skippedBuildKey) as? Int,
                    deferredBuild: deferredBuild, userInitiated: phase == .checking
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
        guard case .available(let manifest) = phase else { return }
        defaults.set(manifest.build, forKey: Self.skippedBuildKey)
        phase = readyUpdate.map(Phase.ready) ?? .idle
        window?.close()
        isBannerDismissed = true
    }

    func deferUpdate() {
        window?.close()
    }

    // The title bar, Escape and the footer buttons share the same dismissal rules.
    func windowWillClose() {
        window = nil
        switch phase {
        case .available(let manifest):
            deferredBuild = manifest.build
            isBannerDismissed = false
        case .ready:
            isBannerDismissed = false
        case .checking, .upToDate, .cannotUpdateInPlace, .failed:
            cancelCheck()
            phase = readyUpdate.map(Phase.ready) ?? .idle
        case .idle, .downloading, .preparing, .installing:
            break
        }
    }

    func startDownload() {
        guard case .available(let manifest) = phase, isEnabled, model?.processInstanceLease.isHeld == true,
              let bundleIdentifier, let currentBuild else { return }
        guard UpdateInstaller.canUpdate(appURL) else { phase = .cannotUpdateInPlace; return }
        phase = .downloading(manifest, UpdateDownloadProgress(bytesWritten: 0, manifestLength: manifest.length))
        downloadTask = Task {
            defer { if !Task.isCancelled { downloadTask = nil } }
            // A cancelled attempt may still be unwinding inside ditto when the user retries.
            let directory = updatesDirectory.appendingPathComponent("\(manifest.build)-\(UUID().uuidString)")
            let archive = directory.appendingPathExtension("zip")
            defer { try? FileManager.default.removeItem(at: archive) }
            do {
                try Task.checkCancellation()
                let team = try Self.currentTeamIdentifier()
                try await download(manifest, to: archive)
                try Task.checkCancellation()
                phase = .preparing(manifest)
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
                if let previous = readyUpdate {
                    try? FileManager.default.removeItem(at: previous.bundleURL.deletingLastPathComponent())
                }
                readyUpdate = update
                phase = .ready(update)
                isBannerDismissed = false
                showWindow()
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                    userInfo: [.announcement: "JiGuang Vision \(manifest.version) 已就绪，可以重启并更新。",
                               .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            } catch {
                try? FileManager.default.removeItem(at: directory)
                guard !Task.isCancelled else { return }
                phase = .failed(manifest: manifest, message: Self.failureMessage(error))
                showWindow()
            }
        }
    }

    func cancelDownload() {
        let manifest: UpdateManifest
        switch phase {
        case .downloading(let current, _), .preparing(let current): manifest = current
        default: return
        }
        stopDownload()
        phase = .available(manifest)
        deferredBuild = manifest.build
        isBannerDismissed = false
        window?.close()
    }

    private func stopDownload() {
        downloadTask?.cancel()
        activeTransfer?.cancel()
        activeTransfer = nil
        downloadTask = nil
    }

    private func download(_ manifest: UpdateManifest, to archive: URL) async throws {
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
                try await run(transfer, manifest: manifest, archive: archive, resuming: resumeData != nil)
                return
            } catch {
                try Task.checkCancellation()
                guard UpdateDownloadPolicy.isRetryable(error),
                      let delay = UpdateDownloadPolicy.retryDelay(afterAttempt: attempt),
                      case .downloading(_, let progress) = phase else { throw error }
                resumeData = (error as? URLError)?.downloadTaskResumeData
                attempt += 1
                for seconds in (1...Int(delay.components.seconds)).reversed() {
                    phase = .downloading(manifest, UpdateDownloadProgress(
                        bytesWritten: progress.bytesWritten, expectedBytes: progress.totalBytes,
                        retryAttempt: attempt, retryDelaySeconds: seconds
                    ))
                    try await Task.sleep(for: .seconds(1))
                    try Task.checkCancellation()
                }
                phase = .downloading(manifest, UpdateDownloadProgress(
                    bytesWritten: resumeData == nil ? 0 : progress.bytesWritten, expectedBytes: progress.totalBytes
                ))
            }
        }
    }

    private func run(
        _ transfer: URLSessionDownloadTask, manifest: UpdateManifest, archive: URL, resuming: Bool
    ) async throws {
        activeTransfer = transfer
        defer { if activeTransfer === transfer { activeTransfer = nil } }
        let identifier = transfer.taskIdentifier
        try await withCheckedThrowingContinuation { continuation in
            transfer.delegate = UpdateDownloadDelegate(
                destination: archive, manifestLength: manifest.length, resuming: resuming, completion: continuation
            ) { [weak self] progress in
                guard let self, self.activeTransfer?.taskIdentifier == identifier else { return }
                self.phase = .downloading(manifest, progress)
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
