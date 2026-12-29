import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

// Adding, scanning and removing inputs, and browsing the queue.
extension AppModel {
    func chooseFiles() {
        guard !isScanningFiles, queueIntakeAllowed() else { return }
        let urls = dialogs.chooseItems(AppOpenPanel(
            title: mode.expectsImages ? "选择要超分的图片" : "选择要处理的视频",
            prompt: "添加",
            allowsMultipleSelection: true,
            allowedContentTypes: mode.expectsImages ? CameraRAW.imageContentTypes : [.movie, .video]
        ))
        if !urls.isEmpty { addURLs(urls) }
    }

    func openExternalURLs(_ urls: [URL]) {
        guard queueIntakeAllowed() else { return }
        let presetFiles = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "jgvpreset" }
        for file in presetFiles { importPreset(from: file) }
        let urls = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() != "jgvpreset" }
        guard !urls.isEmpty else { return }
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

        let targetMode: TaskMode = if isProcessing {
            activeProcessingSession?.mode ?? mode
        } else if let firstSupported {
            if SupportedMedia.accepts(firstSupported, for: .imageUpscale) {
                .imageUpscale
            } else {
                mode.expectsImages ? .videoUpscale : mode
            }
        } else {
            mode
        }
        if !isProcessing, mode != targetMode { mode = targetMode }

        addURLs(urls)
    }

    func chooseFolder() {
        guard !isScanningFiles, queueIntakeAllowed() else { return }
        let directory = dialogs.chooseItems(AppOpenPanel(
            title: "选择素材文件夹", prompt: "扫描文件夹", canChooseFiles: false, canChooseDirectories: true
        )).first
        if let directory { addDirectory(directory) }
    }

    func addURLs(_ urls: [URL]) {
        guard !isScanningFiles else {
            alertMessage = "正在扫描素材文件夹；可等待完成或先取消扫描。"
            return
        }
        guard queueIntakeAllowed() else { return }
        let intakeMode = isProcessing ? activeProcessingSession?.mode ?? mode : mode
        var skippedCount = 0
        var existing = Set(selectedFiles.map(\.standardizedFileURL))
        var filesToAdd: [URL] = []
        let otherMode: TaskMode = intakeMode.expectsImages ? .videoUpscale : .imageUpscale
        var alternate: [URL] = []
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
                if SupportedMedia.accepts(standardized, for: otherMode) {
                    alternate.append(standardized)
                } else if SupportedMedia.accepts(standardized, for: intakeMode), existing.insert(standardized).inserted {
                    filesToAdd.append(standardized)
                } else {
                    skippedCount += 1
                }
            }
        }
        if isProcessing {
            // The running queue decides; nothing is listed that will not run.
            if !filesToAdd.isEmpty {
                do {
                    filesToAdd = try appendToRunningQueue(filesToAdd)
                    selectedFiles += filesToAdd
                } catch {
                    filesToAdd = []
                    alertMessage = "没有添加素材：\(error.localizedDescription)"
                }
            }
        } else if !filesToAdd.isEmpty {
            selectedFiles.append(contentsOf: filesToAdd)
            cancelCompletionAction()
            closePreview()
            if directories.isEmpty { refreshModelRecommendation() }
        }
        let parked = parkedQueues.park(alternate, fromFolder: false, whileProcessing: intakeMode)
        if parked > 0 {
            cancelCompletionAction()
            explainSplit(currentCount: filesToAdd.count, parkedCount: parked, mode: intakeMode)
        }
        if skippedCount > 0, alertMessage == nil {
            alertMessage = "已添加 \(filesToAdd.count) 个素材，另有 \(skippedCount) 个格式不支持或已在队列中。"
        }
        if !directories.isEmpty { scanDirectories(directories) }
    }

    func addDirectory(_ directory: URL) {
        guard !isScanningFiles, queueIntakeAllowed() else { return }
        scanDirectories([directory])
    }

    func cancelFileScan() {
        cancelFileScan(resetStatus: false)
        refreshModelRecommendation()
    }

    private func explainSplit(currentCount: Int, parkedCount: Int, mode: TaskMode) {
        let current = mode.expectsImages ? "图片" : "视频"
        let other = mode.expectsImages ? "视频" : "图片"
        let prefix = currentCount > 0 ? "当前\(current)队列新增 \(currentCount) 个素材。" : ""
        alertMessage = "\(prefix)已将 \(parkedCount) 个\(other)加入\(other)队列。切换到\(other)任务即可查看和处理。"
    }

    func remove(_ url: URL) {
        removeQueueItems([url])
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
        guard !directories.isEmpty, !isScanningFiles, queueIntakeAllowed() else { return }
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
        invalidateModelRecommendation()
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
            // Use the same discovery and output exclusions for both families.
            let primary = try MediaFileDiscovery.discover(in: scannableDirectories, mode: selectedMode,
                                                           excludingSubtrees: excludedOutputSubtrees)
            let other = try MediaFileDiscovery.discover(in: scannableDirectories,
                mode: selectedMode.expectsImages ? .videoUpscale : .imageUpscale,
                excludingSubtrees: excludedOutputSubtrees)
            return (primary, other.files)
        }
        fileScanTask = Task { [weak self] in
            do {
                let (result, alternate) = try await withTaskCancellationHandler {
                    try await discoveryTask.value
                } onCancel: {
                    discoveryTask.cancel()
                }
                @MainActor func isCurrent(_ model: AppModel) -> Bool {
                    !Task.isCancelled && generation == model.fileScanGeneration && selectedMode == model.mode
                        && selectedOutputDirectory == model.options.outputDirectory?.standardizedFileURL
                }
                @MainActor func newFiles(_ model: AppModel) -> [URL] {
                    var existing = Set(model.selectedFiles.map(\.standardizedFileURL))
                    return result.files.filter { existing.insert($0.standardizedFileURL).inserted }
                }
                guard let self, isCurrent(self) else { return }
                guard !self.isTaskConfigurationFrozen, !self.isWaitingForTermination else {
                    self.cancelFileScan(resetStatus: false)
                    return
                }
                var filesToAdd = newFiles(self)
                var joinsRunningBatch = false
                if self.isProcessing, !filesToAdd.isEmpty {
                    do {
                        filesToAdd = try self.appendToRunningQueue(filesToAdd)
                        joinsRunningBatch = true
                    } catch RunningQueueError.sealed {
                        // The last file is done and the batch is being wrapped
                        // up. What was found forms the next queue.
                        self.fileScanDetail = "扫描完成，正在等待当前批次收尾…"
                        await self.processingTask?.value
                        guard isCurrent(self) else { return }
                        filesToAdd = newFiles(self)
                        if !filesToAdd.isEmpty, !self.allowTaskConfigurationEditing() { filesToAdd = [] }
                    }
                }
                let parked = self.parkedQueues.park(alternate, fromFolder: true, whileProcessing: selectedMode)
                if parked > 0 { self.cancelCompletionAction() }
                if !filesToAdd.isEmpty || parked > 0 { self.recordFolderRoots(scannableDirectories) }
                let addedCount = filesToAdd.count
                if !filesToAdd.isEmpty {
                    self.selectedFiles.append(contentsOf: filesToAdd)
                    self.folderDiscoveredInputPaths.formUnion(
                        filesToAdd.map { $0.standardizedFileURL.path }
                    )
                    // Sleeping or quitting was meant for the batch before.
                    if !joinsRunningBatch { self.cancelCompletionAction() }
                }
                self.isScanningFiles = false
                self.fileScanTask = nil
                let skippedSuffix = result.skippedEntryCount > 0
                    ? "，跳过 \(result.skippedEntryCount) 个非普通或不可读项目"
                    : ""
                let blockedSuffix = blockedDirectoryCount > 0
                    ? "，另阻止回扫 \(blockedDirectoryCount) 个输出目录内文件夹"
                    : ""
                // A running batch keeps the folder roots it started with.
                let layoutSuffix = joinsRunningBatch && addedCount > 0 && self.options.outputNaming.preserveFolderStructure
                    ? "；处理中加入的文件夹不保留目录层级" : ""
                self.fileScanDetail = "已检查 \(result.examinedEntryCount) 项，新增 \(addedCount) 个素材\(skippedSuffix)\(blockedSuffix)\(layoutSuffix)"
                if parked > 0 {
                    if self.selectedFiles.isEmpty, !self.isProcessing, !self.isTaskConfigurationFrozen {
                        self.mode = selectedMode.expectsImages ? .videoUpscale : .imageUpscale
                        self.fileScanDetail = "已自动切换到\(self.mode.title)，新增 \(parked) 个素材"
                    } else {
                        self.explainSplit(currentCount: addedCount, parkedCount: parked, mode: selectedMode)
                    }
                }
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
                self.fileScanDetail = "没有加入文件夹中的素材"
                self.alertMessage = "无法加入文件夹中的素材：\(error.localizedDescription)"
                if !self.selectedFiles.isEmpty { self.refreshModelRecommendation() }
            }
        }
    }

    func cancelFileScan(resetStatus: Bool) {
        guard fileScanTask != nil || isScanningFiles else {
            if resetStatus && !fileScanDetail.isEmpty { fileScanDetail = "" }
            return
        }
        fileScanGeneration += 1
        fileScanTask?.cancel()
        fileScanTask = nil
        if isScanningFiles { isScanningFiles = false }
        let detail = resetStatus ? "" : "文件夹扫描已取消"
        if fileScanDetail != detail { fileScanDetail = detail }
    }

    var currentQueue: MediaQueueState {
        MediaQueueState(files: selectedFiles, folderDiscoveredInputPaths: folderDiscoveredInputPaths,
                        browsingURL: browsingURL, locks: queuePresetLocks)
    }

    /// Adding inputs is possible before a run and, through the running queue,
    /// during one.
    func queueIntakeAllowed() -> Bool {
        guard !isWaitingForTermination, allowManualQueueChanges(), !isCleaningRecoveryArtifacts else { return false }
        guard isProcessing else { return allowTaskConfigurationEditing() }
        guard let runningQueue, !runningQueue.isSealed, processingTask?.isCancelled != true else {
            alertMessage = isRunningSample ? "正在试做，请在它完成后再添加素材。" : "当前批次即将结束，请在它完成后再添加素材。"
            return false
        }
        return true
    }

    /// Whether this input can be moved or removed right now.
    func canEditQueueItem(_ url: URL) -> Bool {
        guard watchFolder.run == nil, !isTaskConfigurationFrozen, !isWaitingForTermination, !isCleaningRecoveryArtifacts,
              !isGeneratingPreview, !isEditingImageProtection, processingTask?.isCancelled != true else { return false }
        return isProcessing ? runningQueue?.isEditable(url) == true : !isScanningFiles
    }

    /// Accepts inputs into the running batch and returns those that joined it.
    private func appendToRunningQueue(_ inputs: [URL]) throws -> [URL] {
        guard let runningQueue else { throw RunningQueueError.sealed }
        let session = runningQueue.session
        _ = try processor.preflightQueue(inputs: inputs, locks: QueuePresetLocks(), mode: session.mode,
                                         options: session.options)
        let added = try runningQueue.append(inputs).added
        activeProcessingSession = runningQueue.session
        updateQueueTotal(by: added.count)
        return added
    }

    /// Moves waiting inputs so that `index` of the other waiting inputs stay
    /// in front of them. Started inputs keep their row.
    private func moveInRunningQueue(_ items: [URL], after index: Int) {
        guard let runningQueue else { return }
        let waiting: [URL]
        do {
            waiting = try runningQueue.move(items, after: index)
        } catch {
            alertMessage = "没有调整顺序：\(error.localizedDescription)"
            return
        }
        activeProcessingSession = runningQueue.session
        let paths = Set(waiting.map(\.path))
        var next = waiting.makeIterator()
        selectedFiles = selectedFiles.map { paths.contains($0.standardizedFileURL.path) ? next.next() ?? $0 : $0 }
    }

    enum QueueMove { case first, up, down, last }

    func canMoveQueueItem(_ url: URL, _ move: QueueMove) -> Bool {
        guard canEditQueueItem(url) else { return false }
        let waiting = runningQueue?.unstartedInputs ?? selectedFiles
        let item = runningQueue == nil ? url : url.standardizedFileURL
        switch move {
        case .first, .up: return waiting.first != item
        case .down, .last: return waiting.last != item
        }
    }

    func moveQueueItem(_ url: URL, _ move: QueueMove) {
        guard canMoveQueueItem(url, move) else { return }
        let waiting = runningQueue?.unstartedInputs ?? selectedFiles
        guard let index = waiting.firstIndex(of: runningQueue == nil ? url : url.standardizedFileURL) else { return }
        let target = switch move {
        case .first: 0
        case .up: index - 1
        case .down: index + 1
        case .last: waiting.count - 1
        }
        if isProcessing {
            moveInRunningQueue([url], after: target)
        } else if allowTaskConfigurationEditing() {
            var files = selectedFiles
            files.insert(files.remove(at: index), at: target)
            selectedFiles = files
        }
    }

    /// Drag and drop inside the list; `destination` is an offset before the move.
    func moveQueueItems(from offsets: IndexSet, to destination: Int) {
        // SwiftUI may deliver a drag after a concurrent completion pruned the list.
        guard !offsets.isEmpty, offsets.allSatisfy(selectedFiles.indices.contains),
              (0...selectedFiles.count).contains(destination) else { return }
        let moving = offsets.map { selectedFiles[$0] }
        guard moving.allSatisfy(canEditQueueItem) else {
            if isProcessing { alertMessage = RunningQueueError.alreadyStarted.errorDescription }
            return
        }
        let chosen = Set(moving)
        if isProcessing {
            let ahead = selectedFiles[..<destination].filter { !chosen.contains($0) && canEditQueueItem($0) }.count
            moveInRunningQueue(moving, after: ahead)
        } else if allowTaskConfigurationEditing() {
            let target = destination - offsets.count(in: 0..<destination)
            var files = selectedFiles.filter { !chosen.contains($0) }
            files.insert(contentsOf: moving, at: target)
            selectedFiles = files
        }
    }

    func applyChangedOutputDirectoryBoundary() {
        let interruptedScan = fileScanTask != nil || isScanningFiles
        if interruptedScan { cancelFileScan(resetStatus: true) }

        var removedCount = 0
        if let outputDirectory = options.outputDirectory?.standardizedFileURL {
            let filtered = parkedQueues.applyOutputBoundary(outputDirectory, current: currentQueue)
            removedCount = filtered.removedCount
            if removedCount > 0 {
                let retained = Set(filtered.queue.files + parkedQueues.files)
                parkedFailures.removeAll { !retained.contains($0.input) }
                failedItems.removeAll { !retained.contains($0.input) }
            }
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
        // All three video modes accept exactly the same media.
        guard oldMode.expectsImages != newMode.expectsImages else { return }

        // Each media family has its own browsing cursor. An index in the
        // outgoing queue does not identify the user's choice in this queue.
        let incoming = parkedQueues.swap(outgoing: currentQueue, from: oldMode).supported(in: newMode)
        isSwappingQueues = true
        defer { isSwappingQueues = false }
        if selectedFiles != incoming.files { selectedFiles = incoming.files }
        if browsingURL != incoming.browsingURL { browsingURL = incoming.browsingURL }
        folderDiscoveredInputPaths = incoming.folderDiscoveredInputPaths
        queuePresetLocks = incoming.locks
        queueSelection = Set([incoming.browsingURL].compactMap { $0 })
        let outgoingFailures = failedItems
        failedItems = parkedFailures
        parkedFailures = outgoingFailures
    }

    func selectBrowsingFile(_ url: URL) {
        guard selectedFiles.contains(url), browsingURL != url, !isGeneratingPreview else { return }
        browsingURL = url
        refreshModelRecommendation()
    }

    func reconcileBrowsingSelection(previousFiles: [URL]) {
        guard browsingURL == nil || !selectedFiles.contains(browsingURL!) else { return }
        let index = browsingURL.flatMap { previousFiles.firstIndex(of: $0) } ?? 0
        let next = selectedFiles.isEmpty ? nil : selectedFiles[min(index, selectedFiles.count - 1)]
        if browsingURL != next { browsingURL = next }
    }

    func workspacePreviewDidStart(_ input: URL) {
        guard browsingURL == input else { return }
        if workspacePreviewInput != input, workspacePreviewSourceRevision != nil { workspacePreviewSourceRevision = nil }
        workspacePreviewInput = input
        unavailableWorkspacePreviewInput = nil
        if !isLoadingWorkspacePreview { isLoadingWorkspacePreview = true }
    }

    func workspacePreviewDidFinish(_ input: URL, media: WorkspaceMedia?) {
        guard browsingURL == input else { return }
        workspacePreviewInput = input
        unavailableWorkspacePreviewInput = nil
        if isLoadingWorkspacePreview { isLoadingWorkspacePreview = false }
        let size = media.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }
        if workspacePreviewPixelSize != size { workspacePreviewPixelSize = size }
        if browsingVideoDuration != media?.duration { browsingVideoDuration = media?.duration }
        let sourceChanged = workspacePreviewSourceRevision != nil && workspacePreviewSourceRevision != media?.sourceRevision
        if workspacePreviewSourceRevision != media?.sourceRevision { workspacePreviewSourceRevision = media?.sourceRevision }
        if sourceChanged { refreshUpscaleEstimates() }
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
