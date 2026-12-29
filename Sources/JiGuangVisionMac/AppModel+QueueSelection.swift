import AppKit
import JiGuangVisionCore

extension AppModel {
    var queueOptionsWithRoots: ProcessingOptions {
        var value = options
        if value.outputNaming.preserveFolderStructure { value.outputNaming.folderRoots = folderRoots }
        return value
    }

    func queuePreflightIssue(inputs: [URL], locks: QueuePresetLocks? = nil) -> String? {
        do {
            let watched = currentWatchClaim?.configuration
            let recipes = try (locks ?? queuePresetLocks).recipes(for: inputs, mode: watched?.preset.mode ?? mode,
                                                                 options: watched?.options ?? options)
            for recipe in recipes where !toolStatus.isReady(for: recipe.mode, options: recipe.options) {
                return toolStatus.missingSummary(for: recipe.mode, options: recipe.options)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func reconcileQueueSelection() {
        let retained = queueSelection.intersection(selectedFiles)
        let next = retained.isEmpty ? Set([browsingURL].compactMap { $0 }) : retained
        if next != queueSelection { queueSelection = next }
        if !queuePresetLocks.isEmpty {
            let locks = queuePresetLocks.keeping(selectedFiles)
            if queuePresetLocks != locks { queuePresetLocks = locks }
        }
    }

    /// The preview has one cursor even when the list has many selected rows.
    func selectQueueItems(_ selection: Set<URL>) {
        guard !isGeneratingPreview else { return }
        let valid = selection.intersection(selectedFiles)
        let added = valid.subtracting(queueSelection)
        queueSelection = valid
        if let input = selectedFiles.first(where: added.contains) {
            selectBrowsingFile(input)
        } else if browsingURL.map(valid.contains) != true, let input = selectedFiles.first(where: valid.contains) {
            selectBrowsingFile(input)
        }
    }

    var selectedQueueItems: [URL] {
        selectedFiles.filter(queueSelection.contains)
    }

    var canEditQueueSelection: Bool {
        !queueSelection.isEmpty && !isWaitingForTermination && queueSelection.allSatisfy(canEditQueueItem)
    }

    func lockQueueSelection(to preset: ProcessingPreset?) {
        let items = selectedQueueItems
        guard canEditQueueSelection, !items.isEmpty else { return }
        var locks = queuePresetLocks
        locks.assign(preset, to: items)
        if preset != nil || isProcessing, let issue = queuePreflightIssue(inputs: items, locks: locks) {
            alertMessage = "无法更改选中素材的预设，\(issue)"
            return
        }
        if isProcessing {
            guard let runningQueue else { return }
            do {
                _ = try processor.preflightQueue(inputs: items, locks: locks, mode: mode,
                                                 options: runningQueue.session.options)
                try runningQueue.assign(preset, to: items)
                activeProcessingSession = runningQueue.session
            } catch {
                alertMessage = "未更改选中素材，\(error.localizedDescription)"
                return
            }
        }
        queuePresetLocks = locks
        closePreview()
        let status = preset.map { "锁定为“\($0.name)”" } ?? "改为跟随当前设置"
        announceQueueChange("已将 \(items.count) 个素材\(status)")
    }

    func resetQueueSelection() {
        guard !isProcessing, canEditQueueSelection else { return }
        let previous = failedItems.count
        failedItems.removeAll { queueSelection.contains($0.input) }
        let reset = previous - failedItems.count
        guard reset > 0 else { return }
        live.progress = 0
        live.stage = "等待开始"
        live.stageDetail = "已将 \(reset) 个失败素材重置为待处理"
        announceQueueChange(live.stageDetail)
    }

    func removeQueueItems(_ items: [URL]) {
        let chosen = Set(items).intersection(selectedFiles)
        guard !chosen.isEmpty, allowManualQueueChanges(), !isWaitingForTermination, !isGeneratingPreview, !isEditingImageProtection,
              !isCleaningRecoveryArtifacts, processingTask?.isCancelled != true else { return }
        if isProcessing {
            guard let runningQueue else { return }
            do {
                try runningQueue.remove(Array(chosen))
            } catch {
                alertMessage = "没有移除素材，\(error.localizedDescription)"
                return
            }
            activeProcessingSession = runningQueue.session
            updateQueueTotal(by: -chosen.count)
        } else {
            guard !isScanningFiles, allowTaskConfigurationEditing() else { return }
        }
        failedItems.removeAll { chosen.contains($0.input) }
        selectedFiles.removeAll(where: chosen.contains)
        folderDiscoveredInputPaths.subtract(chosen.map { $0.standardizedFileURL.path })
        closePreview()
        refreshModelRecommendation()
        announceQueueChange("已从队列移除 \(chosen.count) 个素材")
    }

    private func announceQueueChange(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}
