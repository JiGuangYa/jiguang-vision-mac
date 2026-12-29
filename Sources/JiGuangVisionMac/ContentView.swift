import AppKit
import JiGuangVisionCore
import SwiftUI
import UniformTypeIdentifiers

private final class DropURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var indexedURLs: [(index: Int, url: URL)] = []

    func append(_ url: URL, at index: Int) {
        lock.lock()
        indexedURLs.append((index, url))
        lock.unlock()
    }

    func orderedURLs() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return indexedURLs.sorted { $0.index < $1.index }.map(\.url)
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updateController: UpdateController
    @StateObject private var fullscreen = ComparisonFullscreenController()
    @StateObject private var displayCatalog = DisplayCatalog()
    @VisionAccessibility private var accessibility
    @State private var isDropTarget = false
    @State private var showsLogs = false
    @State private var showsCompletedOutputs = true
    @State private var showsFailures = true
    @State private var showsInspector = true
    @State private var showsSettingsSheet = false
    @State private var imageProtectionRequest: ImageProtectionEditorRequest?
    /// Waits for the compact settings sheet to close; a window shows one
    /// sheet at a time.
    @State private var pendingImageProtectionRequest: ImageProtectionEditorRequest?
    @State private var showsProcessingDetails = false
    @State private var workspacePreviewRevision: UInt64 = 0
    @State private var windowSize = CGSize(width: 1180, height: 820)
    private var windowWidth: CGFloat { windowSize.width }

    var body: some View {
        workspace
        .modifier(WorkspaceInspectorModifier(
            wide: windowWidth >= 1000,
            showsInspector: Binding(
                get: { showsInspector && !fullscreen.isComparingFullscreen },
                set: { if !fullscreen.isComparingFullscreen { showsInspector = $0 } }
            ),
            showsSheet: $showsSettingsSheet,
            onSheetDismiss: {
                guard let request = pendingImageProtectionRequest else { return }
                pendingImageProtectionRequest = nil
                imageProtectionRequest = request
            },
            panel: {
                InspectorPanel(model: model, displayCatalog: displayCatalog,
                               openImageProtectionEditor: openImageProtectionEditor)
                    .equatable()
            }
        ))
        .background {
            WorkspaceWindowSizeReader { windowSize = $0 }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .background {
            QueueWindowCommands(model: model, fullscreen: fullscreen)
                .frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .background {
            ComparisonFullscreenWindowReader(controller: fullscreen)
                .frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background { alertHost }
        .sheet(isPresented: $model.showsProcessingHistory) {
            ProcessingHistoryView(model: model)
        }
        .sheet(item: $imageProtectionRequest, onDismiss: { model.isEditingImageProtection = false }) { request in
            ImageProtectionEditor(request: request, parentSize: windowSize,
                automaticProtection: model.options.protectImageText,
                automaticFaces: model.options.protectImageFaces,
                featherRadius: model.options.imageProtectionFeatherRadius,
                existing: model.options.imageProtectionSelections.first { $0.input == request.input.standardizedFileURL },
                save: model.saveImageProtection,
                close: { imageProtectionRequest = nil; model.isEditingImageProtection = false })
        }
        .sheet(isPresented: Binding(
            get: { model.hasPreviewComparison },
            set: { if !$0 { model.closePreview() } }
        )) {
            if let comparison = model.previewComparison {
                PreviewComparisonSheet(
                    comparison: comparison,
                    parentWindowSize: windowSize,
                    chooseModel: model.choosePreviewModel,
                    close: model.closePreview
                )
            } else if let comparison = model.enginePreviewComparison {
                EnginePreviewComparisonSheet(
                    comparison: comparison,
                    parentWindowSize: windowSize,
                    chooseEngine: model.choosePreviewEngine,
                    close: model.closePreview
                )
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                if fullscreen.isComparingFullscreen {
                    actionBarStatus.frame(maxWidth: 300)
                } else { compactModePicker }
            }
            ToolbarItem(placement: .primaryAction) {
                if fullscreen.isComparingFullscreen { actionBarControls }
            }
            ToolbarItemGroup(placement: .automatic) {
                Button(action: model.chooseFiles) {
                    Label("添加文件", systemImage: "plus")
                }
                .help(model.mode.expectsImages ? "添加图片（⌘O）" : "添加视频（⌘O）")
                .disabled(model.isScanningFiles || model.isTaskConfigurationFrozen)
                .accessibilityIdentifier("toolbar.addFiles")

                Button(action: model.chooseFolder) {
                    Label("添加文件夹", systemImage: "folder.badge.plus")
                }
                .help("扫描素材文件夹（⇧⌘O）")
                .disabled(model.isScanningFiles || model.isTaskConfigurationFrozen)
                .accessibilityIdentifier("toolbar.addFolder")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("历史记录…") { model.showsProcessingHistory = true }
                        .accessibilityIdentifier("toolbar.history")
                    Divider()
                    Button("比较忠实超分模型", action: model.generatePreview)
                        .disabled(!model.canGeneratePreview)
                    Button("忠实 / 生成式局部对比", action: model.generateEnginePreview)
                        .disabled(!model.canGenerateEnginePreview)
                    Divider()
                    Button("检查环境", action: model.refreshTools)
                        .accessibilityIdentifier("toolbar.refreshEnvironment")
                    Button("导出诊断…", action: model.exportDiagnostics)
                        .accessibilityIdentifier("toolbar.exportDiagnostics")
                        .accessibilityHint("选择脱敏摘要或完整报告，保存为文本文件")
                    Button("检查更新…", action: updateController.checkForUpdates)
                        .disabled(!updateController.isEnabled)
                        .accessibilityIdentifier("toolbar.checkForUpdates")
                    Button("打开 Release 下载页", action: model.openReleaseDownloads)
                } label: {
                    // The glass toolbar already draws the circle around the symbol.
                    Label("更多", systemImage: VisionDesign.supportsLiquidGlass ? "ellipsis" : "ellipsis.circle")
                }
                .help("更多工具")
                .accessibilityIdentifier("toolbar.more")

                // Trailing view control, kept out of the add-media glass group.
                Button {
                    if windowWidth >= 1000 { showsInspector.toggle() }
                    else { showsSettingsSheet.toggle() }
                } label: {
                    Label("处理设置", systemImage: "sidebar.right")
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .help("显示或隐藏处理设置（⌥⌘I）")
                .accessibilityValue(windowWidth >= 1000 ? (showsInspector ? "检查器已显示" : "检查器已隐藏") : (showsSettingsSheet ? "设置面板已显示" : "设置面板已隐藏"))
                .accessibilityIdentifier("toolbar.inspector")
                .disabled(fullscreen.isComparingFullscreen)
            }
        }
        .onAppear {
            fullscreen.hasComparison = { [weak model = model] in model?.selectedImageResult != nil }
            fullscreen.requiresTerminationReview = { [weak model = model] in model.map { !$0.canRestartForUpdate } ?? false }
            accessibility.recordIsolatedTestConfiguration()
        }
        .onChange(of: fullscreen.isComparingFullscreen) { active in
            if active { showsSettingsSheet = false }
        }
        .onChange(of: model.selectedImageResult?.id) { id in
            if id == nil, fullscreen.isComparingFullscreen { fullscreen.toggle() }
        }
        .onChange(of: model.isGeneratingPreview) { active in
            if active { showsSettingsSheet = false }
        }
        .onChange(of: model.isInstallingGenerativeModels) { active in
            if active { showsSettingsSheet = false }
        }
    }

    /// Presents queued alerts one at a time. Each message gets a fresh host
    /// so the next one is presented once the previous alert has closed.
    private var alertHost: some View {
        let current = model.pendingAlerts.first
        return Color.clear
            .alert("JiGuang Vision", isPresented: Binding(
                get: { current != nil },
                set: { if !$0, let current { model.dismissAlert(current.id) } }
            )) {
                Button("好") { if let current { model.dismissAlert(current.id) } }
            } message: {
                Text(current?.message ?? "")
            }
            .id(current?.id)
    }

    private func openImageProtectionEditor() {
        guard model.canEditPhotoFidelity, let input = model.browsingURL else { return }
        model.closePreview()
        model.isEditingImageProtection = true
        let request = ImageProtectionEditorRequest(input: input)
        if showsSettingsSheet {
            // Presented from the settings sheet's dismissal callback.
            pendingImageProtectionRequest = request
            showsSettingsSheet = false
        } else {
            imageProtectionRequest = request
        }
    }

    private var compactModePicker: some View {
        Picker("任务模式", selection: $model.mode) {
            ForEach(TaskMode.allCases) { mode in
                Group {
                    if windowWidth >= 1000 {
                        Text(mode.title)
                    } else {
                        Label(mode.title, systemImage: icon(for: mode))
                            .labelStyle(.iconOnly)
                    }
                }
                .tag(mode)
                .help(mode.title)
                .accessibilityIdentifier("mode.\(mode.rawValue)")
            }
        }
        .pickerStyle(.segmented)
        .frame(width: windowWidth >= 1000 ? 390 : 190)
        .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen || model.isGeneratingPreview)
        .accessibilityLabel("任务模式")
        .accessibilityValue("已选择 \(model.mode.title)，共 4 项")
        .accessibilityIdentifier("mode.group")
        .id(windowWidth >= 1000)
    }

    private var workspace: some View {
        // Bound the workspace to the offered safe-area size. Fixed queue and
        // detail minima must never push the bottom actions outside the window.
        GeometryReader { viewport in
          VStack(spacing: 0) {
            if !fullscreen.isComparingFullscreen && !updateController.isWindowVisible {
                UpdateBanner(controller: updateController, canRestart: model.canRestartForUpdate)
            }
            if model.interruptedSession != nil && !fullscreen.isComparingFullscreen {
                ScrollView { interruptedSessionPanel.padding(12) }
                    .frame(maxHeight: min(140, viewport.size.height * 0.22))
            }
            if !model.environmentReady && !fullscreen.isComparingFullscreen {
                Label(model.environmentSummary, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.selectedFiles.isEmpty && !(model.mode.expectsImages && !model.imageResults.isEmpty) {
                dropZone
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
            } else {
                GeometryReader { content in
                    VStack(spacing: 0) {
                        let selectedImageResult = model.selectedImageResult
                        if let result = selectedImageResult {
                            ResultComparisonView(result: result, model: model, fullscreen: fullscreen)
                                .id(result.id)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if let url = model.browsingURL {
                            let execution = model.queuePresetLocks.recipe(for: url, mode: model.mode, options: model.options).options
                            WorkspaceCanvas(url: url, outputSizing: execution.imageOutputSizing,
                                            crop: execution.photoAdjustments.crop, scale: execution.scale,
                                            canPoint: model.canPointPhotoFocus(for: url),
                                            onFocus: { model.setPhotoFocus($0, for: url) },
                                            isProcessing: model.isProcessing,
                                            onLoadStarted: { model.workspacePreviewDidStart(url) },
                                            onTimeChanged: { model.browsingVideoTime = $0 }) { media in
                                // Refresh the selected thumbnail after a new
                                // decode or retry, including missing sources.
                                guard model.browsingURL == url else { return }
                                model.workspacePreviewDidFinish(url, media: media)
                                workspacePreviewRevision &+= 1
                            }
                                .equatable()
                                .id(url)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if model.browsingURL == nil && selectedImageResult == nil {
                            Text(model.showsImageResults ? "选择一条结果查看对比" : "队列为空")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if let summary = model.activeVideoSegmentSummary, model.isProcessing, !fullscreen.isComparingFullscreen {
                            Text(summary)
                                .font(.callout.monospacedDigit())
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .accessibilityLabel("当前队列，" + summary)
                                .accessibilityIdentifier("queue.videoSegments")
                        }
                        WorkspaceQueue(model: model, fullscreen: fullscreen, previewRevision: workspacePreviewRevision,
                                       maximumHeight: content.size.height - 168)
                            .frame(height: fullscreen.isComparingFullscreen ? 0 : nil)
                            .clipped()
                            .accessibilityHidden(fullscreen.isComparingFullscreen)
                            .disabled(fullscreen.isComparingFullscreen)
                    }
                    .frame(width: content.size.width, height: content.size.height)
                }
            }
            if !fullscreen.isComparingFullscreen && (model.isProcessing || !model.completedOutputs.isEmpty || !model.failedItems.isEmpty || model.recoveryWarning != nil || model.batchReview != nil) {
                DisclosureGroup("处理详情", isExpanded: $showsProcessingDetails) {
                    ScrollView { progressPanel.padding(12) }
                        .frame(maxHeight: min(180, viewport.size.height * (model.interruptedSession == nil ? 0.34 : 0.20)))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .accessibilityIdentifier("workspace.processingDetails")
            }
          }
          .frame(width: viewport.size.width, height: viewport.size.height)
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            guard !model.isScanningFiles, !model.isTaskConfigurationFrozen else { return false }
            return handleDrop(providers)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if !fullscreen.isComparingFullscreen {
            actionBar
                .visionFloatingGlass(.bar) { bar in
                    bar
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(.bar)
                        .overlay(alignment: .top) { Divider() }
                }
                .visionFloatingGlassMargin([.horizontal, .bottom], 8)
          }
        }
        .onChange(of: model.failedItems.count) { count in
            if count > 0 { showsProcessingDetails = true }
        }
        .onChange(of: model.completedOutputs.count) { count in
            if count > 0 { showsProcessingDetails = true }
        }
    }

    private var dropZone: some View {
        VStack(spacing: 12) {
            if model.isScanningFiles {
                ProgressView()
                    .controlSize(.large)
                Text("正在后台扫描素材")
                    .font(.headline)
                Text(model.fileScanDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button("取消扫描", action: model.cancelFileScan)
                    .buttonStyle(.bordered)
                    .foregroundStyle(.red)
                    .accessibilityLabel("取消文件夹扫描")
                    .accessibilityIdentifier("input.cancelFolderScan")
            } else {
                Image(systemName: model.mode.expectsImages ? "photo.on.rectangle.angled" : "film.stack")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(isDropTarget ? VisionDesign.accent : .secondary)
                    .accessibilityHidden(true)
                Text(model.mode.expectsImages ? "拖放图片到这里" : "拖放视频到这里")
                    .font(.headline)
                Text(model.fileScanDetail.isEmpty ? "支持多选，也可以扫描整个文件夹" : model.fileScanDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                VisionGlassEffectGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        Button("选择文件", action: model.chooseFiles)
                            .visionPrimaryButtonStyle()
                            .accessibilityLabel(model.mode.expectsImages ? "选择图片" : "选择视频")
                            .accessibilityHint("打开文件选择窗口，可一次选择多个素材")
                            .accessibilityIdentifier("input.chooseFiles")
                            .disabled(model.isTaskConfigurationFrozen)
                        Button(action: model.chooseFolder) {
                            Text("选择文件夹")
                                .foregroundStyle(VisionDesign.controlLabel)
                        }
                        .visionSecondaryButtonStyle()
                        .accessibilityLabel("选择素材文件夹")
                        .accessibilityHint("递归扫描文件夹中的兼容素材")
                        .accessibilityIdentifier("input.chooseFolder")
                        .disabled(model.isTaskConfigurationFrozen)
                    }
                }
                Label("素材仅在本机处理", systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 200)
        .background(isDropTarget ? VisionDesign.accent.opacity(0.08) : .clear,
                    in: RoundedRectangle(cornerRadius: 20))
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
            guard !model.isScanningFiles, !model.isTaskConfigurationFrozen else { return false }
            return handleDrop(providers)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.mode.expectsImages ? "图片导入区" : "视频导入区")
        .accessibilityHint("可拖入多个文件，也可使用选择文件或选择文件夹按钮")
        .accessibilityIdentifier("input.dropZone")
    }


    private var interruptedSessionPanel: some View {
        Group {
            if let session = model.interruptedSession {
                let isTaskConfigurationLocked = model.isTaskConfigurationLocked
                HStack(alignment: .top, spacing: 13) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .foregroundStyle(.orange)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(isTaskConfigurationLocked ? "任务已安全暂停" : "发现上次未正常结束的任务")
                            .font(.headline)
                        Text("剩余 \(session.remainingInputs.count) 个素材；已完成 \(session.completedOutputs.count) 个结果会保留，不会重复计算。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let segmentSummary = model.videoSegmentRecoverySummary {
                            Text(segmentSummary)
                                .accessibilityIdentifier("recovery.videoSegments")
                                .fixedSize(horizontal: false, vertical: true)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(session.startedAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 6) {
                        if !session.mode.expectsImages, !session.remainingInputs.isEmpty {
                            HStack {
                                Button("接管并继续", action: model.continueInterruptedVideo)
                                    .buttonStyle(.borderedProminent)
                                    .keyboardShortcut("r", modifiers: [.command, .option])
                                    .accessibilityLabel("接管并继续未完成的视频任务")
                                    .accessibilityIdentifier("recovery.continueVideo")
                                    .disabled(model.isCleaningRecoveryArtifacts || model.takeoverPreflightFailed || model.isProcessing)
                                Button("清理未完成缓存", action: model.requestClearVideoCaches)
                                    .help("保留原片、已发布的成品和待处理队列")
                                    .accessibilityLabel("仅清理本任务的未完成视频缓存")
                                    .accessibilityIdentifier("recovery.clearVideoCache")
                                    .disabled(model.isCleaningRecoveryArtifacts || model.isProcessing)
                            }
                        }
                        HStack {
                            Button(isTaskConfigurationLocked ? "放弃剩余任务" : "忽略", action: model.requestDismissInterruptedSession)
                                .buttonStyle(.bordered)
                                .accessibilityLabel(isTaskConfigurationLocked ? "放弃剩余任务并保留已完成输出" : "忽略上次任务")
                                .accessibilityIdentifier("recovery.dismiss")
                                .disabled(model.isCleaningRecoveryArtifacts)
                            if let action = model.recoveryCardAction {
                                Button(action == .reload ? "重新读取恢复记录" : "恢复任务", action: model.restoreInterruptedSession)
                                    .buttonStyle(.borderedProminent)
                                    .tint(.orange)
                                    .accessibilityLabel(action == .reload ? "重新读取恢复记录" : "恢复上次未完成任务")
                                    .accessibilityIdentifier("recovery.restore")
                                    .disabled(model.isCleaningRecoveryArtifacts)
                            }
                        }
                    }
                }
                .padding(15)
                .background(Color.orange.opacity(0.075), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                }
            }
        }
    }

    private var progressPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProcessingProgressHeader(live: model.live, hasFailures: !model.failedItems.isEmpty)

            if let recoveryWarning = model.recoveryWarning {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(recoveryWarning)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    if model.canRetryRecoveryCleanup {
                        Button("重试清理", action: model.retryRecoveryCleanup)
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .accessibilityLabel("重试清理暂存目录与恢复记录")
                            .accessibilityIdentifier("recovery.retryCleanup")
                    } else if model.canRetryContinuationSave {
                        Button("重试保存续跑点", action: model.retryContinuationSave)
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .accessibilityLabel("重试保存安全续跑点")
                            .accessibilityIdentifier("recovery.retryContinuationSave")
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            }

            if let review = model.batchReview, !model.isProcessing {
                BatchReviewSummaryView(model: model, report: review, parentSize: windowSize)
                    .id(review.id)
            }

            if !model.completedOutputs.isEmpty || !model.failedItems.isEmpty {
                HStack {
                    if !model.completedOutputs.isEmpty {
                        Label("成功 \(model.completedOutputs.count) 个", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("成功 \(model.completedOutputs.count) 个")
                            .accessibilityIdentifier("processing.successCount")
                    }
                    if !model.failedItems.isEmpty {
                        Label("失败 \(model.failedItems.count) 个", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityLabel("失败 \(model.failedItems.count) 个")
                            .accessibilityIdentifier("processing.failureCount")
                    }
                    Spacer()
                    if model.canRetryFailed {
                        Button("仅重试失败项", action: model.retryFailed)
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .accessibilityLabel("仅重试失败项")
                            .accessibilityHint("修复源文件或参数后重新处理失败项，已经完成的输出不会重复计算")
                            .accessibilityIdentifier("processing.retryFailures")
                    }
                    if !model.completedOutputs.isEmpty {
                        Button("在访达中显示全部", action: model.openOutputFolder)
                            .accessibilityLabel("在访达中显示全部输出")
                            .accessibilityIdentifier("outputs.revealAll")
                    }
                }
                .font(.subheadline)
            }

            if !model.completedOutputs.isEmpty {
                DisclosureGroup("成功输出", isExpanded: $showsCompletedOutputs) {
                    CompletedOutputsList(completedOutputs: model.completedOutputs, selectedCompletedOutput: model.selectedCompletedOutput, owner: model)
                        .equatable()
                }
                .font(.caption)
            }

            if !model.failedItems.isEmpty {
                DisclosureGroup("失败明细", isExpanded: $showsFailures) {
                    FailedItemsList(failedItems: model.failedItems, owner: model)
                        .equatable()
                }
                .font(.caption)
            }

            DisclosureGroup("处理日志", isExpanded: $showsLogs) {
                LiveProcessingLog(live: model.live)
                    .frame(height: 150)
                    .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
                    .foregroundStyle(.white.opacity(0.88))
                HStack {
                    Spacer()
                    Button("导出诊断", action: model.exportDiagnostics)
                        .font(.caption)
                        .accessibilityLabel("导出处理诊断")
                        .accessibilityIdentifier("processing.exportDiagnostics")
                    Button("复制脱敏摘要", action: model.copyLog)
                        .font(.caption)
                        .accessibilityLabel("复制脱敏诊断摘要")
                        .accessibilityIdentifier("processing.copyLog")
                    Button("复制完整日志…", action: model.copyFullLog)
                        .font(.caption)
                        .accessibilityLabel("复制包含隐私信息的完整日志")
                        .accessibilityIdentifier("processing.copyFullLog")
                }
            }
            .font(.caption)
        }
        .padding(16)
        .visionSurface()
    }

    private var actionBar: some View {
        let status = actionBarStatus
        let controls = actionBarControls
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                status
                Spacer(minLength: 16)
                controls
            }
            VStack(alignment: .leading, spacing: 8) {
                status
                HStack {
                    Spacer()
                    controls
                }
            }
        }
    }

    private var actionBarStatus: some View {
        VStack(alignment: .leading, spacing: 5) {
            actionBarPrimaryStatus
            if model.usesGenerativeImageEngine, !model.selectedFiles.isEmpty,
               !model.isProcessing, !model.isInstallingGenerativeModels,
               !model.isScanningFiles, !model.isGeneratingPreview {
                GenerativeOutputNotice(expanded: false)
                    .accessibilityIdentifier("processing.generativeOutputNotice")
            }
        }
    }

    @ViewBuilder
    private var actionBarPrimaryStatus: some View {
        if model.isInstallingGenerativeModels {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(model.modelInstallStage)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .accessibilityIdentifier("modelInstall.actionStage")
                    Text(model.modelInstallProgress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: model.modelInstallProgress)
                    .frame(minWidth: 180, maxWidth: 300)
                    .tint(VisionDesign.accent)
                    .accessibilityLabel("VOSR 模型安装进度")
                    .accessibilityValue(Text(String(format: "%.0f%%", model.modelInstallProgress * 100)))
                    .accessibilityHint(model.modelInstallDetail)
                    .accessibilityIdentifier("modelInstall.actionProgress")
            }
        } else if model.isScanningFiles {
            Label(model.fileScanDetail, systemImage: "folder.badge.gearshape")
                .foregroundStyle(VisionDesign.accent)
        } else if model.isProcessing {
            ProcessingActionStatus(live: model.live, hasFailures: !model.failedItems.isEmpty)
        } else if !model.environmentReady {
            Label(
                model.usesGenerativeImageEngine
                    ? "请安装同版本 VOSR Core ML 模型包"
                    : "应用组件不完整，请重新下载完整应用",
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
        } else if model.isGeneratingPreview {
            PreviewActionStatus(live: model.live)
        } else if model.selectedFiles.isEmpty, !model.modelInstallStage.isEmpty {
            Text(model.modelInstallStage)
                .foregroundStyle(model.modelInstallRequiresAttention ? Color.orange : Color.secondary)
                .help(model.modelInstallDetail)
                .accessibilityHint(model.modelInstallDetail)
                .accessibilityIdentifier("modelInstall.result")
        } else {
            Text(actionBarStatusText)
                .foregroundStyle(.secondary)
        }
    }

    private var actionBarControls: some View {
        HStack(spacing: 8) {
            if !model.environmentReady {
                Button(model.usesGenerativeImageEngine ? "获取模型包" : "重新下载", action: model.openReleaseDownloads)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("environment.openRelease")
            }
            if model.isInstallingGenerativeModels {
                Button(model.isCancellingGenerativeModelInstall ? "正在结束…" : "取消安装", action: model.cancelGenerativeModelInstall)
                    .visionSecondaryButtonStyle()
                    .disabled(model.isCancellingGenerativeModelInstall)
                    .help("取消尚未提交的安装；已开始替换时会先完成安全收尾（⌘.）")
                    .accessibilityLabel("取消 VOSR 模型安装")
                    .accessibilityIdentifier("modelInstall.cancelAction")
            } else if model.isProcessing {
                if !model.isRunningSample {
                    Picker("完成后动作", selection: $model.completionAction) {
                        ForEach(CompletionAction.allCases, id: \.self) { action in
                            Text(action.title).tag(action)
                        }
                    }
                    .fixedSize()
                    .help("只对当前这一批有效；完成后有 60 秒可以取消")
                    .accessibilityIdentifier("processing.completionAction")
                }
                Button(model.isPaused ? "继续" : "暂停") { model.togglePause() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut("p", modifiers: [.command, .option])
                    .accessibilityLabel(model.isPaused ? "继续处理任务" : "暂停处理任务")
                    .accessibilityIdentifier("processing.pause")
                Button("取消任务", action: model.cancel)
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .accessibilityIdentifier("processing.cancel")
            } else if model.isGeneratingPreview {
                Button("取消预览", action: model.cancelPreview)
                    .visionSecondaryButtonStyle()
                    .disabled(model.isCancellingPreview)
                    .accessibilityIdentifier("preview.cancelAction")
            } else if model.completionActionRemainingSeconds > 0 {
                Text("\(model.completionActionRemainingSeconds) 秒后\(model.pendingCompletionAction.title)")
                    .monospacedDigit()
                Button("取消", action: model.cancelCompletionAction)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("取消\(model.pendingCompletionAction.title)")
                    .accessibilityIdentifier("processing.cancelCompletionAction")
            } else {
                if !model.mode.expectsImages {
                    Picker("试做时长", selection: $model.sampleSeconds) {
                        ForEach(VideoSamplePlan.durations, id: \.self) { Text("\($0) 秒").tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("试做时长")
                    .accessibilityIdentifier("processing.sampleSeconds")
                    Button("试做", action: model.startSample)
                        .buttonStyle(.bordered)
                        .keyboardShortcut("t", modifiers: [.command, .shift])
                        .disabled(!model.canStartSample)
                        .help("用当前素材的实际配方试做 \(model.sampleSeconds) 秒，自动同步对比原片与成品")
                        .accessibilityLabel("试做 \(model.sampleSeconds) 秒")
                        .accessibilityHint("从当前画面开始，临近片尾时向前取景，不改变队列和处理范围")
                        .accessibilityIdentifier("processing.sample")
                }
                Button(action: model.start) {
                    Label(model.startActionTitle, systemImage: "play.fill")
                        .frame(minWidth: 150)
                }
                .visionPrimaryButtonStyle()
                .controlSize(.large)
                .disabled(!model.canStart || (!model.mode.expectsImages && model.invalidVideoRangeInput != nil))
                .accessibilityLabel(model.startActionTitle)
                .accessibilityHint(model.usesGenerativeImageEngine
                    ? "\(model.startActionHint)。\(GenerativeOutputGuidance.accessibilitySummary)"
                    : model.startActionHint)
                .accessibilityIdentifier("processing.start")
            }
        }
    }

    private var actionBarStatusText: String {
        if model.isTaskConfigurationLocked {
            return "续跑点已保存，只会处理剩余素材"
        }
        if model.isRetryingFailedQueue {
            return "已完成结果会保留，只重试失败项"
        }
        if let estimate = model.videoUpscaleEstimate {
            return "预计 AI 超分\(VideoUpscaleEstimate.durationDescription(seconds: estimate.seconds))"
                + (estimate.isMeasuredOnThisMac ? "（按本机实测速度）" : "（按参考速度粗估）")
        }
        return model.selectedFiles.isEmpty ? "添加素材后即可开始" : "输出文件名将自动生成"
    }

    private func icon(for mode: TaskMode) -> String {
        switch mode {
        case .imageUpscale: return "photo.badge.arrow.down"
        case .videoUpscale: return "4k.tv"
        case .videoInterpolate: return "forward.frame.fill"
        case .videoEnhance: return "wand.and.stars"
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let candidates = providers.enumerated().filter {
            $0.element.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !candidates.isEmpty else { return false }

        let group = DispatchGroup()
        let collector = DropURLCollector()
        for (index, provider) in candidates {
            group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                defer { group.leave() }
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                collector.append(url, at: index)
            }
        }

        group.notify(queue: .main) {
            let urls = collector.orderedURLs()
            guard !urls.isEmpty else { return }
            // Same intake as Finder “Open With”: switch to the dropped media
            // family and report skipped files instead of dropping them silently.
            Task { @MainActor in model.openExternalURLs(urls) }
        }
        return true
    }
}
