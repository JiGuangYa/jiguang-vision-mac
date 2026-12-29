import JiGuangVisionCore
import SwiftUI

/// This row observes the current selection even when the surrounding
/// environment section compares equal. View tasks own all background work.
struct LocalPerformanceRow: View {
    @ObservedObject var model: AppModel
    @State private var operation: UUID?
    @State private var status = ""
    @State private var report: EngineBenchmarkReport?
    @State private var refresh = UUID()

    private var idle: Bool {
        model.canRestartForUpdate && !model.isLoadingWorkspacePreview && !model.isEditingImageProtection
            && !model.isAnalyzingRecommendation
    }

    private var warmURL: URL? {
        let options = model.options
        guard idle, operation == nil, model.mode.performsUpscale,
              !model.mode.expectsImages || (options.imageEngine == .faithful && options.imageAIStrength > 0)
        else { return nil }
        var requested = options.scale
        if model.mode.expectsImages, options.imageOutputSizing != .scale,
           let size = model.workspacePreviewPixelSize, let width = Int(exactly: size.width),
           let height = Int(exactly: size.height), width > 0, height > 0 {
            if let pixels = options.imageOutputSizing.customPixels, !(1...32768).contains(pixels) { return nil }
            if case .display(let target, _) = options.imageOutputSizing, !target.isValid { return nil }
            let plan = ImageTargetPlan.plan(sourceWidth: width, sourceHeight: height,
                                            sizing: options.imageOutputSizing, scale: options.scale)
            guard !plan.outputLimitExceeded, let scale = plan.requestedScale else { return nil }
            requested = scale
        }
        let scale = options.currentModel.inferenceScale(for: requested)
        return model.toolStatus.coreMLModelURL(for: options, inferenceScale: scale)
    }

    var body: some View {
        let selected = warmURL
        let request = operation
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button(request == nil ? "本机性能测试" : "取消测速") {
                    if request == nil {
                        status = "正在准备本机测试…"
                        operation = UUID()
                    } else {
                        cancel()
                    }
                }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(request == nil && (!idle || !model.toolStatus.coreMLUpscaleReady))
                .accessibilityIdentifier("environment.benchmark")
                .accessibilityLabel(request == nil ? "运行本机性能测试并校准估时" : "取消本机性能测试")
                .help("使用本机生成的测试画面，实测超分与补帧速度，更新耗时估算（⌥⌘B）")
                if request != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("正在测试本机性能")
                }
            }
            if !status.isEmpty {
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("environment.benchmarkStatus")
            }
            if let report {
                Text(summary(report)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("上次本机校准")
                    .accessibilityValue(summary(report))
                    .accessibilityIdentifier("environment.benchmarkResult")
            }
            if let seconds = model.interpolationEstimateSeconds, model.mode.performsInterpolation {
                Text("按本机实测，补帧预计\(ImageUpscaleEstimate.durationDescription(seconds: seconds))")
                    .font(.caption).accessibilityIdentifier("environment.interpolationEstimate")
            }
        }
        .task(id: selected, priority: .background) {
            guard let selected else { return }
            try? await CoreMLUpscaleRunner.prewarm(selected)
        }
        .onChange(of: idle) { available in
            if !available, operation != nil { cancel() }
        }
        .onChange(of: model.options) { _ in
            if !model.mode.expectsImages { model.refreshVideoUpscaleEstimate() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh = UUID()
        }
        .task(id: refresh, priority: .utility) {
            let stored = await Task.detached(priority: .utility) { BenchmarkStore().load() }.value
            guard !Task.isCancelled, operation == nil else { return }
            install(stored)
        }
        .task(id: request, priority: .utility) {
            guard let request else { return }
            do {
                let result = try await EngineBenchmark.run(tools: model.toolStatus) { stage in
                    Task { @MainActor in
                        if operation == request { status = "正在测试\(stage)…" }
                    }
                }
                guard operation == request, !Task.isCancelled else { return }
                if result.canSave {
                    install(result)
                    status = "已更新本机耗时估算"
                } else {
                    status = "部分引擎测试失败，已保留之前的校准。请检查模型和补帧工具。"
                }
            } catch {
                guard operation == request, !Task.isCancelled else { return }
                status = "无法完成本机校准，请检查可用空间与模型后重试。"
            }
            operation = nil
        }
    }

    private func install(_ value: EngineBenchmarkReport?) {
        report = value
        if model.aiCalibration.apply(value) { model.refreshUpscaleEstimates() }
    }

    private func cancel() {
        operation = nil
        status = "已取消测速，保留原有校准"
    }

    private func summary(_ report: EngineBenchmarkReport) -> String {
        var values = ["已校准 \(report.models.filter { $0.status == .measured }.count) 个超分模型"]
        if let rate = report.models.first(where: { $0.id == "span-photo-x2" })?.megapixelsPerSecond {
            values.append(String(format: "照片快速 2× %.2f 百万像素/秒", rate))
        }
        for item in report.interpolation {
            let name = item.id == InterpolationEngine.rife.rawValue ? "RIFE" : "系统补帧"
            if let fps = item.framesPerSecond {
                values.append(String(format: "%@ %.1f 帧/秒", name, fps))
            } else {
                values.append("\(name)不可用")
            }
        }
        return values.joined(separator: " · ")
    }
}
