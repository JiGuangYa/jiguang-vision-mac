import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

// Adding, scanning and removing inputs, and browsing the queue.
extension AppModel {
    func chooseFiles() {
        guard !isProcessing, !isScanningFiles, allowTaskConfigurationEditing() else { return }
        let urls = dialogs.chooseItems(AppOpenPanel(
            title: mode.expectsImages ? "选择要超分的图片" : "选择要处理的视频",
            prompt: "添加",
            allowsMultipleSelection: true,
            allowedContentTypes: mode.expectsImages ? [.image] : [.movie, .video]
        ))
        if !urls.isEmpty { addURLs(urls) }
    }

    func openExternalURLs(_ urls: [URL]) {
        guard !isProcessing else {
            alertMessage = "当前任务正在处理，请完成或取消后再添加素材。"
            return
        }
        guard allowTaskConfigurationEditing() else { return }
        let directories = urls.filter { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        let directoryPaths = Set(directories.map { $0.standardizedFileURL.path })
        let firstSupported = urls.first(where: {
            !directoryPaths.contains($0.standardizedFileURL.path)
                && (SupportedMedia.accepts($0, for: .imageUpscale)
                    || SupportedMedia.accepts($0, for: .videoUpscale))
        })
        guard firstSupported != nil || !directories.isEmpty else {
            alertMessage = urls.count == 1
                ? "不支持的素材格式：\(urls[0].lastPathComponent)"
                : "所选文件中没有支持的图片或视频。"
            return
        }

        let targetMode: TaskMode = if let firstSupported {
            if SupportedMedia.accepts(firstSupported, for: .imageUpscale) {
                .imageUpscale
            } else {
                mode.expectsImages ? .videoUpscale : mode
            }
        } else {
            mode
        }
        if mode != targetMode { mode = targetMode }

        let accepted = urls.filter {
            !directoryPaths.contains($0.standardizedFileURL.path)
                && SupportedMedia.accepts($0, for: targetMode)
        }
        addURLs(accepted + directories)
        let skippedCount = urls.count - accepted.count - directories.count
        if skippedCount > 0 {
            alertMessage = "已添加 \(accepted.count) 个素材；另有 \(skippedCount) 个与当前任务类型不兼容，已跳过。"
        }
    }

    func chooseFolder() {
        guard !isProcessing, !isScanningFiles, allowTaskConfigurationEditing() else { return }
        let directory = dialogs.chooseItems(AppOpenPanel(
            title: "选择素材文件夹", prompt: "扫描文件夹", canChooseFiles: false, canChooseDirectories: true
        )).first
        if let directory { addDirectory(directory) }
    }

    func addURLs(_ urls: [URL]) {
        guard !isProcessing else {
            alertMessage = "当前任务正在处理，请完成或取消后再添加素材。"
            return
        }
        guard !isScanningFiles else {
            alertMessage = "正在扫描素材文件夹；可等待完成或先取消扫描。"
            return
        }
        guard allowTaskConfigurationEditing() else { return }
        var existing = Set(selectedFiles.map(\.standardizedFileURL))
        var filesToAdd: [URL] = []
        var directories: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                directories.append(url)
            } else {
                let standardized = url.standardizedFileURL
                // An explicitly selected file is intentional even if the same
                // path was previously found by a folder scan.
                folderDiscoveredInputPaths.remove(standardized.path)
                if SupportedMedia.accepts(standardized, for: mode), existing.insert(standardized).inserted {
                    filesToAdd.append(standardized)
                }
            }
        }
        if !filesToAdd.isEmpty {
            selectedFiles.append(contentsOf: filesToAdd)
            closePreview()
            if directories.isEmpty { refreshModelRecommendation() }
        }
        if !directories.isEmpty { scanDirectories(directories) }
    }

    func addDirectory(_ directory: URL) {
        guard !isProcessing, !isScanningFiles, allowTaskConfigurationEditing() else { return }
        scanDirectories([directory])
    }

    func cancelFileScan() {
        cancelFileScan(resetStatus: false)
        refreshModelRecommendation()
    }

    func remove(_ url: URL) {
        guard allowTaskConfigurationEditing() else { return }
        selectedFiles.removeAll { $0 == url }
        folderDiscoveredInputPaths.remove(url.standardizedFileURL.path)
        closePreview()
        refreshModelRecommendation()
    }

    func clearFiles() {
        guard !isProcessing, allowTaskConfigurationEditing() else { return }
        cancelFileScan(resetStatus: true)
        selectedFiles.removeAll()
        folderDiscoveredInputPaths.removeAll(keepingCapacity: true)
        completedOutputs.removeAll()
        completedOutputPaths.removeAll(keepingCapacity: true)
        failedItems.removeAll()
        terminalDiagnosticFailure = nil
        lastAttemptedDiagnosticInputs = nil
        preservesRecoveredOutputsOnNextStart = false
        restoredSessionPendingTakeover = nil
        continuationSavePending = false
        live.progress = 0
        live.stage = "等待开始"
        live.stageDetail = ""
        closePreview()
        refreshModelRecommendation()
    }

    func scanDirectories(_ directories: [URL]) {
        guard !directories.isEmpty, !isProcessing, !isScanningFiles else { return }
        let selectedOutputDirectory = options.outputDirectory?.standardizedFileURL
        let scannableDirectories: [URL]
        let blockedDirectoryCount: Int
        if let selectedOutputDirectory {
            scannableDirectories = directories.filter {
                !MediaFileDiscovery.isInsideExcludedSubtree(
                    $0,
                    excludedSubtrees: [selectedOutputDirectory]
                )
            }
            blockedDirectoryCount = directories.count - scannableDirectories.count
        } else {
            scannableDirectories = directories
            blockedDirectoryCount = 0
        }
        guard !scannableDirectories.isEmpty else {
            fileScanDetail = "素材文件夹位于自定义输出目录内，已阻止回扫"
            alertMessage = "所选素材文件夹位于自定义输出目录内。为避免把生成结果再次加入队列，请改选输出目录之外的素材文件夹，或先恢复为素材旁默认输出。手动选择单个文件仍可继续。"
            return
        }
        closePreview()
        recommendationTask?.cancel()
        recommendationTask = nil
        recommendationGeneration += 1
        isAnalyzingRecommendation = false
        modelRecommendation = nil
        fileScanGeneration += 1
        let generation = fileScanGeneration
        let selectedMode = mode
        let excludedOutputSubtrees = selectedOutputDirectory.map { [$0] } ?? []
        let directoryNames = scannableDirectories.map(\.lastPathComponent)
        isScanningFiles = true
        fileScanDetail = scannableDirectories.count == 1
            ? "正在扫描 \(directoryNames[0])…"
            : "正在扫描 \(scannableDirectories.count) 个文件夹…"

        let discoveryTask = Task.detached(priority: .utility) {
            try MediaFileDiscovery.discover(
                in: scannableDirectories,
                mode: selectedMode,
                excludingSubtrees: excludedOutputSubtrees
            )
        }
        fileScanTask = Task { [weak self] in
            do {
                let result = try await withTaskCancellationHandler {
                    try await discoveryTask.value
                } onCancel: {
                    discoveryTask.cancel()
                }
                guard let self,
                      !Task.isCancelled,
                      generation == self.fileScanGeneration,
                      selectedMode == self.mode,
                      selectedOutputDirectory == self.options.outputDirectory?.standardizedFileURL else { return }

                var existing = Set(self.selectedFiles.map(\.standardizedFileURL))
                let filesToAdd = result.files.filter { existing.insert($0.standardizedFileURL).inserted }
                if !filesToAdd.isEmpty { self.recordFolderRoots(scannableDirectories) }
                let addedCount = filesToAdd.count
                if !filesToAdd.isEmpty {
                    self.selectedFiles.append(contentsOf: filesToAdd)
                    self.folderDiscoveredInputPaths.formUnion(
                        filesToAdd.map { $0.standardizedFileURL.path }
                    )
                }
                self.isScanningFiles = false
                self.fileScanTask = nil
                let skippedSuffix = result.skippedEntryCount > 0
                    ? "，跳过 \(result.skippedEntryCount) 个非普通或不可读项目"
                    : ""
                let blockedSuffix = blockedDirectoryCount > 0
                    ? "，另阻止回扫 \(blockedDirectoryCount) 个输出目录内文件夹"
                    : ""
                self.fileScanDetail = "已检查 \(result.examinedEntryCount) 项，新增 \(addedCount) 个素材\(skippedSuffix)\(blockedSuffix)"
                if !self.selectedFiles.isEmpty {
                    self.refreshModelRecommendation()
                } else {
                    self.alertMessage = "所选文件夹中没有找到当前任务支持的素材。"
                }
            } catch is CancellationError {
                guard let self, generation == self.fileScanGeneration else { return }
                self.isScanningFiles = false
                self.fileScanTask = nil
                self.fileScanDetail = "文件夹扫描已取消"
                if !self.selectedFiles.isEmpty { self.refreshModelRecommendation() }
            } catch {
                guard let self, generation == self.fileScanGeneration else { return }
                self.isScanningFiles = false
                self.fileScanTask = nil
                self.fileScanDetail = "文件夹扫描失败"
                self.alertMessage = "无法扫描素材文件夹：\(error.localizedDescription)"
                if !self.selectedFiles.isEmpty { self.refreshModelRecommendation() }
            }
        }
    }

    func cancelFileScan(resetStatus: Bool) {
        guard fileScanTask != nil || isScanningFiles else {
            if resetStatus { fileScanDetail = "" }
            return
        }
        fileScanGeneration += 1
        fileScanTask?.cancel()
        fileScanTask = nil
        isScanningFiles = false
        fileScanDetail = resetStatus ? "" : "文件夹扫描已取消"
    }

    var currentQueue: MediaQueueState {
        MediaQueueState(files: selectedFiles, folderDiscoveredInputPaths: folderDiscoveredInputPaths, browsingURL: browsingURL)
    }

    func applyChangedOutputDirectoryBoundary() {
        let interruptedScan = fileScanTask != nil || isScanningFiles
        if interruptedScan { cancelFileScan(resetStatus: true) }

        var removedCount = 0
        if let outputDirectory = options.outputDirectory?.standardizedFileURL {
            let filtered = parkedQueues.applyOutputBoundary(outputDirectory, current: currentQueue)
            removedCount = filtered.removedCount
            if filtered.queue.files.count != selectedFiles.count {
                selectedFiles = filtered.queue.files
                folderDiscoveredInputPaths = filtered.queue.folderDiscoveredInputPaths
            }
        }

        guard interruptedScan || removedCount > 0 else { return }
        closePreview()
        refreshModelRecommendation()
        var notices: [String] = []
        if interruptedScan {
            notices.append("输出目录已改变，正在进行的文件夹扫描已取消；请重新扫描以应用新边界。")
        }
        if removedCount > 0 {
            notices.append("已从队列移除位于新输出目录内的 \(removedCount) 个扫描素材，避免再次处理软件输出。手动选择的文件不受影响。")
        }
        fileScanDetail = notices.joined(separator: " ")
        alertMessage = notices.joined(separator: "\n\n")
    }

    func retainFolderDiscoveryMarkersForCurrentQueue() {
        let currentPaths = Set(selectedFiles.map { $0.standardizedFileURL.path })
        folderDiscoveredInputPaths.formIntersection(currentPaths)
    }

    /// Remembers scanned folders for "保留文件夹结构". They stay with the queue
    /// rather than in `options`: they are neither a setting nor part of a preset.
    func recordFolderRoots(_ directories: [URL]) {
        // Folders whose files have all left both queues no longer count, so a
        // new folder with the same name is not numbered because of them.
        let queued = (selectedFiles + parkedQueues.files).map { $0.standardizedFileURL.path }
        folderRoots.removeAll { root in
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            return !queued.contains { $0.hasPrefix(prefix) }
        }
        for root in directories.map(\.standardizedFileURL) where !folderRoots.contains(root) {
            folderRoots.append(root)
        }
    }

    func swapSelectedQueue(from oldMode: TaskMode, to newMode: TaskMode) {
        guard oldMode.expectsImages != newMode.expectsImages else {
            selectedFiles.removeAll { !SupportedMedia.accepts($0, for: newMode) }
            retainFolderDiscoveryMarkersForCurrentQueue()
            return
        }

        // Each media family has its own browsing cursor. An index in the
        // outgoing queue does not identify the user's choice in this queue.
        let incoming = parkedQueues.swap(outgoing: currentQueue, from: oldMode).supported(in: newMode)
        selectedFiles = incoming.files
        browsingURL = incoming.browsingURL
        folderDiscoveredInputPaths = incoming.folderDiscoveredInputPaths
    }

    func selectBrowsingFile(_ url: URL) {
        guard selectedFiles.contains(url), browsingURL != url, !isGeneratingPreview else { return }
        browsingURL = url
        refreshModelRecommendation()
    }

    func reconcileBrowsingSelection(previousFiles: [URL]) {
        guard browsingURL == nil || !selectedFiles.contains(browsingURL!) else { return }
        let index = browsingURL.flatMap { previousFiles.firstIndex(of: $0) } ?? 0
        browsingURL = selectedFiles.isEmpty ? nil : selectedFiles[min(index, selectedFiles.count - 1)]
        refreshModelRecommendation()
    }

    func workspacePreviewDidStart(_ input: URL) {
        guard browsingURL == input else { return }
        if workspacePreviewInput != input { workspacePreviewSourceRevision = nil }
        workspacePreviewInput = input
        unavailableWorkspacePreviewInput = nil
        isLoadingWorkspacePreview = true
        workspacePreviewPixelSize = nil
    }

    func workspacePreviewDidFinish(_ input: URL, media: WorkspaceMedia?) {
        guard browsingURL == input, workspacePreviewInput == input else { return }
        isLoadingWorkspacePreview = false
        workspacePreviewPixelSize = media.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }
        workspacePreviewSourceRevision = media?.sourceRevision
        guard let media else {
            unavailableWorkspacePreviewInput = input
            invalidateModelRecommendation()
            return
        }
        // An unchanged reload is display-only: keep dismissal and undo state.
        if !isAnalyzingRecommendation, recommendationSourceRevision != media.sourceRevision {
            refreshModelRecommendation()
        }
    }
}
