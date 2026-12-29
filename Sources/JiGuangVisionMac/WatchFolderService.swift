import Foundation
import JiGuangVisionCore

@MainActor
final class WatchFolderService: ObservableObject {
    struct Run {
        let file: WatchFolderFile
        let configuration: WatchFolderConfiguration
        let selectedImage: UUID?
        let showingImages: Bool
    }

    let store: WatchFolderStore
    private weak var model: AppModel?
    private var polling: Task<Void, Never>?
    private var generation = 0
    private var lastFailure: String?
    private(set) var run: Run?
    @Published private(set) var configuration: WatchFolderConfiguration?
    @Published private(set) var status = "已停用"
    @Published private(set) var issue: String?
    @Published private(set) var scanFailed = false
    @Published private(set) var isSaving = false
    @Published private(set) var heldCount = 0
    var enabled: Bool { configuration?.enabled == true }

    init(directory: URL) { store = WatchFolderStore(directory: directory) }
    deinit { polling?.cancel() }

    func connect(to model: AppModel) {
        guard model.processInstanceLease.isHeld, self.model == nil else { return }
        self.model = model
        do {
            configuration = try store.loadConfiguration()
            startPolling()
        } catch {
            issue = "读取监视配置失败，已停用。请重新选择文件夹和预设。"
        }
    }

    func stop() {
        generation += 1
        polling?.cancel()
        polling = nil
        status = "已停止扫描"
    }

    func configure(input: URL, output: URL, preset: ProcessingPreset, enabled: Bool) async {
        guard let model, !isSaving, !model.isWaitingForTermination else { return }
        isSaving = true
        defer { isSaving = false }
        let token = generation
        do {
            let value = try await Task.detached(priority: .utility) {
                try WatchFolderConfiguration(input: input, output: output, preset: preset, enabled: enabled)
            }.value
            guard token == generation, !model.isWaitingForTermination else { return }
            try save(value)
        } catch {
            issue = "未更改监视设置。\(error.localizedDescription)"
        }
    }

    // An unavailable volume must not prevent the user from disabling monitoring.
    func disable() {
        guard var value = configuration else { return }
        value.enabled = false
        stop()
        do { try save(value) }
        catch { issue = "本次已停止扫描，但未能保存停用状态。请检查可用空间和权限后重试。" }
    }

    private func save(_ value: WatchFolderConfiguration) throws {
        try store.saveConfiguration(value)
        stop()
        configuration = value
        issue = nil
        scanFailed = false
        startPolling()
    }

    var canRetry: Bool {
        enabled && heldCount > 0 && !isSaving && run == nil && model?.canAdmitWatchedFile == true
    }

    func retry() async {
        guard canRetry else { return }
        isSaving = true
        defer { isSaving = false }
        stop()
        let token = generation
        do {
            try await Task.detached(priority: .utility) { [store] in try store.release() }.value
            guard token == generation else { return }
            lastFailure = nil
            heldCount = 0
            issue = nil
            startPolling()
        } catch {
            issue = "无法重新提交未完成素材，已停止扫描。请检查本地记录和磁盘权限。"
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
                    if await self?.ready(file, held: store.heldCount, token: token) == true,
                       let file, try store.reserve(file) {
                        let valid: Bool
                        do { valid = try file.stillReady(in: configuration) }
                        catch {
                            try store.release(file)
                            throw error
                        }
                        let accepted = valid ? await self?.submit(file, configuration: configuration, token: token) : false
                        if accepted != true { try store.release(file) }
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

    private func report(_ error: Error, token: Int) {
        guard generation == token else { return }
        if !scanFailed { scanFailed = true }
        let detail = "无法扫描，请检查本地记录、磁盘或重新授权目录。\(error.localizedDescription)"
        if status != detail { status = detail }
    }

    private func ready(_ file: WatchFolderFile?, held: Int, token: Int) -> Bool {
        guard generation == token, let model else { return false }
        if scanFailed { scanFailed = false }
        if heldCount != held { heldCount = held }
        let next: String
        if let run {
            next = (model.isPaused ? "已暂停" : "正在处理") + "“\(run.file.url.lastPathComponent)”"
        } else if !model.canAdmitWatchedFile {
            next = "等待手动队列、预览或恢复任务结束"
        } else if file != nil {
            return true
        } else if held > 0 {
            next = lastFailure ?? "有未完成的监视任务，请核实输出后再重试。"
        } else {
            next = "监视中，等待文件写入完成"
        }
        if status != next { status = next }
        return false
    }

    private func submit(_ file: WatchFolderFile, configuration: WatchFolderConfiguration, token: Int) async -> Bool {
        guard generation == token, let model, model.canAdmitWatchedFile, !Task.isCancelled else { return false }
        run = Run(file: file, configuration: configuration, selectedImage: model.selectedImageResultID,
                  showingImages: model.showsImageResults)
        status = "正在提交“\(file.url.lastPathComponent)”"
        await model.beginWatchFolderRun(file, preset: configuration.preset)
        // A preflight failure is also held for an explicit retry.
        return true
    }

    func commitHandler(_ history: QueueHistoryWriter) -> @Sendable (ProcessingHistoryEntry) -> Void {
        let records = configuration == nil ? nil : store
        return { entry in
            history.submit(entry)
            records?.committed(input: entry.input)
        }
    }

    func finished(failure: String?) {
        run = nil
        heldCount = store.heldCount
        if let failure { lastFailure = failure }
        if enabled { status = failure ?? "已提交成品，继续监视" }
    }
}
