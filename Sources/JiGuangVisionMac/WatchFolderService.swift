import Foundation
import JiGuangVisionCore

@MainActor
final class WatchFolderService: ObservableObject {
    let store: WatchFolderStore
    private weak var model: AppModel?
    private var polling: Task<Void, Never>?
    private let settingsQueue = DispatchQueue(label: "jgv.watch.settings", qos: .utility)
    private var generation = 0
    private var lastFailure: String?
    private var recovery: WatchFolderClaim?
    @Published private(set) var run: WatchFolderClaim?
    @Published private(set) var configuration: WatchFolderConfiguration?
    @Published private(set) var status = "已停用"
    @Published private(set) var issue: String?
    @Published private(set) var scanFailed = false
    @Published private(set) var isSaving = false
    @Published private(set) var isLoading = false
    @Published private(set) var heldCount = 0
    var enabled: Bool { configuration?.enabled == true }

    init(directory: URL) { store = WatchFolderStore(directory: directory) }
    deinit { polling?.cancel() }

    func connect(to model: AppModel) {
        guard model.processInstanceLease.isHeld, self.model == nil else { return }
        self.model = model
        isLoading = true
        let token = generation
        let session = model.interruptedSession
        Task { [weak self, store] in
            let (settings, owner) = await Task.detached(priority: .utility) {
                let owner = Result {
                    try session.flatMap { try store.claim(for: $0.identifier) }
                }
                return (Result { try store.loadConfiguration() }, owner)
            }.value
            guard let self, token == self.generation else { return }
            self.isLoading = false
            do {
                self.recovery = try owner.get()
                self.configuration = try settings.get()
                self.startPolling()
            } catch {
                self.issue = "读取监视配置或记录失败，已停止扫描。请检查本地记录及文件权限。"
            }
        }
    }

    func owner(of session: PendingProcessingSession?) -> WatchFolderClaim? {
        guard let session, let claim = run ?? recovery, claim.identifier == session.identifier else { return nil }
        return claim
    }

    private func stopPolling() {
        generation += 1
        polling?.cancel()
        polling = nil
        status = "已停止扫描"
    }

    func stop() {
        stopPolling()
        // At application termination drain only an already enqueued settings
        // save, never a directory walk or a call waiting on the main actor.
        settingsQueue.sync {}
    }

    func configure(input: URL, output: URL, preset: ProcessingPreset, enabled: Bool) async {
        guard let model, !isLoading, !isSaving, !model.isWaitingForTermination else { return }
        isSaving = true
        let token = generation
        defer { if token == generation { isSaving = false } }
        do {
            let value = try await Task.detached(priority: .utility) {
                try WatchFolderConfiguration(input: input, output: output, preset: preset, enabled: enabled)
            }.value
            guard token == generation, !model.isWaitingForTermination else { return }
            try await persist(value)
            guard token == generation else { return }
            isSaving = false
            stopPolling()
            configuration = value
            lastFailure = nil
            heldCount = 0
            issue = nil
            scanFailed = false
            startPolling()
        } catch {
            guard token == generation else { return }
            issue = "未更改监视设置。\(Self.detail(error))"
        }
    }

    // Disabling never needs the external volume. Publish the stopped state
    // immediately, even if a durable settings write subsequently fails.
    func disable() async {
        guard var value = configuration else { return }
        value.enabled = false
        stopPolling()
        let token = generation
        configuration = value
        scanFailed = false
        isSaving = true
        status = "已停用"
        defer { if token == generation { isSaving = false } }
        do {
            try await persist(value)
            if token == generation { issue = nil }
        } catch {
            if token == generation { issue = "本次已停止扫描，但未能保存停用状态。请检查可用空间和权限后重试。" }
        }
    }

    private func persist(_ value: WatchFolderConfiguration) async throws {
        try await withCheckedThrowingContinuation { continuation in
            settingsQueue.async { [store] in
                continuation.resume(with: Result { try store.saveConfiguration(value) })
            }
        }
    }

    var canRetry: Bool {
        enabled && heldCount > 0 && !isSaving && run == nil && model?.canAdmitWatchedFile == true
    }

    func retry() async {
        guard canRetry, let configuration else { return }
        isSaving = true
        stopPolling()
        let token = generation
        defer { if token == generation { isSaving = false } }
        do {
            try await Task.detached(priority: .utility) { [store] in try store.retry(in: configuration) }.value
            guard token == generation else { return }
            lastFailure = nil
            heldCount = 0
            issue = nil
            startPolling()
        } catch {
            if token == generation { issue = "无法重新提交未完成素材，已停止扫描。请检查本地记录和磁盘权限。" }
        }
    }

    private func startPolling() {
        guard let configuration, configuration.enabled else { status = "已停用"; return }
        status = "正在检查监视目录…"
        let token = generation
        polling = Task.detached(priority: .utility) { [weak self, store] in
            var scanner = WatchFolderScanner()
            while !Task.isCancelled {
                do {
                    let file = try scanner.scan(configuration, store: store)
                    try Task.checkCancellation()
                    let held = store.heldCount(in: configuration)
                    if await self?.ready(file, held: held, warning: scanner.warning, token: token) == true, let file {
                        let claim = WatchFolderClaim(file: file, configuration: configuration)
                        if try store.reserve(claim) {
                            let valid: Bool
                            do { valid = try file.stillReady(in: configuration) }
                            catch {
                                try store.release(claim)
                                throw error
                            }
                            let accepted = valid ? await self?.submit(claim, token: token) : false
                            if accepted != true { try store.release(claim) }
                        }
                    }
                } catch is CancellationError { return }
                catch {
                    scanner = WatchFolderScanner()
                    await self?.report(error, token: token)
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private static func detail(_ error: Error) -> String {
        (error as? WatchFolderIssue)?.localizedDescription ?? "请检查本地记录、磁盘或重新授权目录。"
    }

    private func report(_ error: Error, token: Int) {
        guard generation == token else { return }
        if !scanFailed { scanFailed = true }
        let detail = "无法扫描，\(Self.detail(error))"
        if status != detail { status = detail }
    }

    private func ready(_ file: WatchFolderFile?, held: Int, warning: String?, token: Int) -> Bool {
        guard generation == token, let model, !isSaving else { return false }
        if scanFailed != (warning != nil) { scanFailed = warning != nil }
        if heldCount != held { heldCount = held }
        let next: String
        if let run {
            next = (model.isPaused ? "已暂停" : "正在处理") + "“\(run.file.url.lastPathComponent)”"
        } else if !model.canAdmitWatchedFile {
            next = "等待手动队列、预览或恢复任务结束"
        } else if file != nil {
            return true
        } else if let warning {
            next = warning
        } else if held > 0 {
            next = lastFailure ?? "有未完成的监视任务，请核实输出后再重试。"
        } else {
            next = "监视中，等待文件写入完成"
        }
        if status != next { status = next }
        return false
    }

    private func submit(_ claim: WatchFolderClaim, token: Int) async -> Bool {
        guard generation == token, let model, !isSaving, run == nil, model.canAdmitWatchedFile,
              !Task.isCancelled else { return false }
        run = claim
        status = "正在提交“\(claim.file.url.lastPathComponent)”"
        await model.beginWatchFolderRun(claim)
        // A preflight failure is also held for an explicit retry.
        return true
    }

    func commitHandler(_ history: QueueHistoryWriter, session: PendingProcessingSession)
        -> @Sendable (ProcessingHistoryEntry) -> Void {
        guard let claim = owner(of: session), claim.matches(session) else { return { history.submit($0) } }
        run = claim
        recovery = nil
        return { [store] entry in
            history.submit(entry)
            store.committed(claim, input: entry.input, output: entry.output)
        }
    }

    func finished(failure: String?, interrupted: Bool) {
        guard let claim = run else { return }
        if interrupted { recovery = claim }
        run = nil
        let token = generation
        guard let configuration else { return }
        Task { [weak self, store] in
            let (held, pending) = await Task.detached(priority: .utility) {
                let pending = (try? store.claim(for: claim.identifier)) != nil
                return (store.heldCount(in: configuration), pending)
            }.value
            guard let self, token == self.generation, self.run == nil else { return }
            self.heldCount = held
            if let failure { self.lastFailure = failure }
            if self.enabled {
                self.status = failure ?? (pending ? "源文件或输出位置已改变，请核实成品后再重试。" : "已提交成品，继续监视")
            }
        }
    }
}
