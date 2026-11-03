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

/// Re-renders only when log lines change, not on every progress tick, and
/// keeps the newest line in view as tool output arrives.
private struct ProcessingLogView: View, Equatable {
    private static let bottomAnchor = "processing.log.bottom"

    let lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Text(lines.joined(separator: "\n"))
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchor)
                }
            }
            .onAppear { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
            .onChange(of: lines) { _ in proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
        }
    }
}


struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updateController: UpdateController
    @StateObject private var fullscreen = ComparisonFullscreenController()
    @StateObject var displayCatalog = DisplayCatalog()
    @VisionAccessibility private var accessibility
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @State private var isDropTarget = false
    @State private var showsLogs = false
    @State private var showsCompletedOutputs = true
    @State private var showsFailures = true
    @State private var showsInspector = true
    @State private var showsSettingsSheet = false
    @State var imageProtectionRequest: ImageProtectionEditorRequest?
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
            panel: { inspectorPanel }
        ))
        .background {
            WorkspaceWindowSizeReader { windowSize = $0 }
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .background {
            ComparisonFullscreenWindowReader(controller: fullscreen)
                .frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background { alertHost }
        .sheet(item: $imageProtectionRequest, onDismiss: { model.isEditingImageProtection = false }) { request in
            ImageProtectionEditor(request: request, parentSize: windowSize,
                automaticProtection: model.options.protectImageText,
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
                .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                .accessibilityIdentifier("toolbar.addFiles")

                Button(action: model.chooseFolder) {
                    Label("添加文件夹", systemImage: "folder.badge.plus")
                }
                .help("扫描素材文件夹（⇧⌘O）")
                .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                .accessibilityIdentifier("toolbar.addFolder")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button("比较忠实超分模型", action: model.generatePreview)
                        .disabled(!model.canGeneratePreview)
                    Button("忠实 / 生成式局部对比", action: model.generateEnginePreview)
                        .disabled(!model.canGenerateEnginePreview)
                    Divider()
                    Button("检查环境", action: model.refreshTools)
                        .accessibilityIdentifier("toolbar.refreshEnvironment")
                    Button("导出诊断…", action: model.exportDiagnostics)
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
            model.refreshTools()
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

    func openImageProtectionEditor() {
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
            if let update = updateController.readyUpdate,
               !updateController.isBannerDismissed, !fullscreen.isComparingFullscreen {
                UpdateBanner(
                    update: update, currentVersion: updateController.currentVersion,
                    needsPassword: updateController.needsPassword, canRestart: model.canRestartForUpdate,
                    restart: updateController.restartToUpdate,
                    dismiss: { updateController.isBannerDismissed = true }
                )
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
                        if let result = model.selectedImageResult {
                            ResultComparisonView(result: result, model: model, fullscreen: fullscreen)
                                .id(result.id)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if let url = model.browsingURL {
                            WorkspaceCanvas(url: url, outputSizing: model.options.imageOutputSizing, isProcessing: model.isProcessing, onLoadStarted: { model.workspacePreviewDidStart(url) }) { media in
                                // Refresh the selected thumbnail after a new
                                // decode or retry, including missing sources.
                                guard model.browsingURL == url else { return }
                                model.workspacePreviewDidFinish(url, media: media)
                                workspacePreviewRevision &+= 1
                            }
                                .id(url)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if model.browsingURL == nil && model.selectedImageResult == nil {
                            Text(model.showsImageResults ? "选择一条结果查看对比" : "队列为空")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        WorkspaceQueue(model: model, previewRevision: workspacePreviewRevision,
                                       maximumHeight: content.size.height - 168)
                            .frame(height: fullscreen.isComparingFullscreen ? 0 : nil)
                            .clipped()
                            .accessibilityHidden(fullscreen.isComparingFullscreen)
                            .disabled(fullscreen.isComparingFullscreen)
                    }
                    .frame(width: content.size.width, height: content.size.height)
                }
            }
            if !fullscreen.isComparingFullscreen && (model.isProcessing || !model.completedOutputs.isEmpty || !model.failedItems.isEmpty || model.recoveryWarning != nil) {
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
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTarget) { providers in
            guard !model.isProcessing, !model.isScanningFiles, !model.isTaskConfigurationFrozen else { return false }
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

    /// Native grouped form, so the inspector follows the system's settings
    /// layout and materials on every supported macOS version.
    private var inspectorPanel: some View {
        Form {
            settingsSections
            Section {
                environmentRows
            } header: {
                Text("本机环境")
            } footer: {
                attribution.frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("workspace.inspector")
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
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTarget) { providers in
            guard !model.isProcessing, !model.isScanningFiles, !model.isTaskConfigurationFrozen else { return false }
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
                HStack(alignment: .top, spacing: 13) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .foregroundStyle(.orange)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.isTaskConfigurationLocked ? "任务已安全暂停" : "发现上次未正常结束的任务")
                            .font(.headline)
                        Text("剩余 \(session.remainingInputs.count) 个素材；已完成 \(session.completedOutputs.count) 个结果会保留，不会重复计算。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(session.startedAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.isTaskConfigurationLocked ? "放弃剩余任务" : "忽略", action: model.requestDismissInterruptedSession)
                        .buttonStyle(.bordered)
                        .accessibilityLabel(model.isTaskConfigurationLocked ? "放弃剩余任务并保留已完成输出" : "忽略上次任务")
                        .accessibilityIdentifier("recovery.dismiss")
                        .disabled(model.isCleaningRecoveryArtifacts)
                    if !model.isTaskConfigurationLocked {
                        Button("恢复任务", action: model.restoreInterruptedSession)
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .accessibilityLabel("恢复上次未完成任务")
                            .accessibilityIdentifier("recovery.restore")
                            .disabled(model.isCleaningRecoveryArtifacts)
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

    /// Rows for the recommendation section of the inspector form: the advice
    /// with its confidence, then the available action and dismissal.
    @ViewBuilder
    var modelRecommendationPanel: some View {
        if model.isAnalyzingRecommendation || model.isLoadingWorkspacePreview {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在判断素材类型…")
                    Text("使用 macOS 本地 Vision 抽样分析，不上传文件，也不会自动修改参数。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if let recommendation = model.modelRecommendation {
            LabeledContent {
                Text(recommendation.confidenceTitle)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(VisionDesign.accent.opacity(0.13), in: Capsule())
            } label: {
                Label {
                    Text("素材建议：\(recommendation.family.title)")
                } icon: {
                    Image(systemName: "sparkles").foregroundStyle(VisionDesign.accent)
                }
                Text(recommendation.reason)
            }
            HStack(spacing: 8) {
                if model.recommendationWasApplied {
                    Label("已采用 \(recommendation.recommendedModel.title)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer(minLength: 4)
                    Button("撤销", action: model.undoModelRecommendation)
                        .disabled(model.isProcessing)
                        .accessibilityLabel("撤销模型建议")
                        .accessibilityIdentifier("recommendation.undo")
                } else if recommendation.isCompatible(with: model.options.model) {
                    Label("当前模型类别合适", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer(minLength: 4)
                } else {
                    Button("采用 \(recommendation.recommendedModel.title)", action: model.applyModelRecommendation)
                        .visionPrimaryButtonStyle()
                        .controlSize(.small)
                        .disabled(model.isProcessing)
                        .accessibilityIdentifier("recommendation.apply")
                    Spacer(minLength: 4)
                }
                Button(action: model.dismissModelRecommendation) {
                    Image(systemName: "xmark").foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .visionIconButtonStyle()
                .help("关闭本次建议")
                .accessibilityLabel("关闭素材建议")
                .accessibilityIdentifier("recommendation.dismiss")
            }
        }
    }

    private var progressPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.stage)
                        .font(.headline)
                        .accessibilityIdentifier("processing.stage")
                    Text(model.stageDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("processing.stageDetail")
                }
                Spacer()
                Text(model.progress, format: .percent.precision(.fractionLength(0)))
                    .font(.title3.monospacedDigit().weight(.semibold))
            }
            ProgressView(value: model.progress)
                .tint(model.failedItems.isEmpty ? VisionDesign.accent : .orange)
                .accessibilityLabel("任务进度")
                .accessibilityValue(Text(String(format: "%.0f%%", model.progress * 100)))
                .accessibilityIdentifier("processing.progress")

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
                        Button("在 Finder 中显示全部", action: model.openOutputFolder)
                            .accessibilityLabel("在 Finder 中显示全部输出")
                            .accessibilityIdentifier("outputs.revealAll")
                    }
                }
                .font(.subheadline)
            }

            if !model.completedOutputs.isEmpty {
                DisclosureGroup("成功输出", isExpanded: $showsCompletedOutputs) {
                    VStack(spacing: 0) {
                        ForEach(model.completedOutputs, id: \.self) { output in
                            HStack(spacing: 9) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(output.lastPathComponent).lineLimit(1)
                                    Text(output.deletingLastPathComponent().path)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("显示") { model.revealOutput(output) }
                                    .font(.caption)
                                    .accessibilityLabel("在 Finder 中显示 \(output.lastPathComponent)")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            if output != model.completedOutputs.last { Divider().padding(.leading, 40) }
                        }
                    }
                    .background(Color.green.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                    .padding(.top, 6)
                }
                .font(.caption)
            }

            if !model.failedItems.isEmpty {
                DisclosureGroup("失败明细", isExpanded: $showsFailures) {
                    VStack(spacing: 0) {
                        ForEach(Array(model.failedItems.enumerated()), id: \.offset) { index, failure in
                            HStack(alignment: .top, spacing: 9) {
                                Image(systemName: "exclamationmark.octagon.fill")
                                    .foregroundStyle(.orange)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(failure.input.lastPathComponent)
                                        .font(.caption.weight(.semibold))
                                        .accessibilityIdentifier("processing.failure.\(index).filename")
                                    Text(DiagnosticPrivacy.safeFailureSummary(failure.message))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibilityIdentifier("processing.failure.\(index).message")
                                    DisclosureGroup("完整技术详情（可能含路径）") {
                                        Text(failure.message)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                            .accessibilityIdentifier("processing.failure.\(index).technicalDetails")
                                    }
                                    .font(.caption2)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            if failure.input != model.failedItems.last?.input { Divider().padding(.leading, 40) }
                        }
                    }
                    .background(Color.orange.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
                    .padding(.top, 6)
                }
                .font(.caption)
            }

            DisclosureGroup("处理日志", isExpanded: $showsLogs) {
                ProcessingLogView(lines: model.logLines)
                    .equatable()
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                actionBarStatus
                Spacer(minLength: 16)
                actionBarControls
            }
            VStack(alignment: .leading, spacing: 8) {
                actionBarStatus
                HStack {
                    Spacer()
                    actionBarControls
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
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(model.stage)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .accessibilityIdentifier("processing.actionStage")
                    Text(model.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: model.progress)
                    .frame(minWidth: 180, maxWidth: 300)
                    .tint(model.failedItems.isEmpty ? VisionDesign.accent : .orange)
                    .accessibilityLabel("\(model.stage)的当前进度")
                    .accessibilityValue(Text(String(format: "%.0f%%", model.progress * 100)))
                    .accessibilityHint(model.stageDetail)
                    .accessibilityIdentifier("processing.actionProgress")
            }
        } else if !model.environmentReady {
            Label(
                model.usesGenerativeImageEngine
                    ? "请安装同版本 VOSR Core ML 模型包"
                    : "应用组件不完整，请重新下载完整应用",
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
        } else if model.isGeneratingPreview {
            Label(model.previewStage, systemImage: "square.split.2x1")
                .foregroundStyle(VisionDesign.accent)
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
                Button("取消任务", action: model.cancel)
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .accessibilityIdentifier("processing.cancel")
            } else if model.isGeneratingPreview {
                Button("取消预览", action: model.cancelPreview)
                    .visionSecondaryButtonStyle()
                    .disabled(model.isCancellingPreview)
                    .accessibilityIdentifier("preview.cancelAction")
            } else {
                Button(action: model.start) {
                    Label(model.startActionTitle, systemImage: "play.fill")
                        .frame(minWidth: 150)
                }
                .visionPrimaryButtonStyle()
                .controlSize(.large)
                .disabled(!model.canStart)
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
        if !model.failedItems.isEmpty {
            return "已完成结果会保留，只重试失败项"
        }
        if let estimate = model.videoUpscaleEstimate {
            return "预计 AI 超分\(VideoUpscaleEstimate.durationDescription(seconds: estimate.seconds))"
                + (estimate.isMeasuredOnThisMac ? "（按本机实测速度）" : "（按参考速度粗估）")
        }
        return model.selectedFiles.isEmpty ? "添加素材后即可开始" : "输出文件名将自动生成"
    }

    private var attribution: some View {
        VStack(spacing: 4) {
            Text("JiGuang 开发 · 为 Apple Silicon 打造的本地图片与视频增强工具")
            Text("技术组件：FFmpeg · Real-ESRGAN · RIFE / ncnn · VOSR · Core ML · Metal")
            Text(versionDescription)
                .accessibilityIdentifier("app.version")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.top, 4)
    }

    private var versionDescription: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        return "版本 \(version)（构建 \(build)）"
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
