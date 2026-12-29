import Combine
import JiGuangVisionCore
import SwiftUI

/// A grouped Form may not instantiate off-screen rows until the user scrolls.
/// The app model owns idle work and calibration, including while this row is hidden.
@MainActor
final class LocalPerformance: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var report: EngineBenchmarkReport?
    private weak var model: AppModel?
    private var subscriptions = Set<AnyCancellable>()
    private var observation: Task<Void, Never>?
    private var reload: Task<Void, Never>?
    private var warmup: Task<Void, Never>?
    private var benchmark: Task<Void, Never>?
    private var selected: URL?
    private var previousOptions: ProcessingOptions?

    var idle: Bool {
        guard let model else { return false }
        return model.canRestartForUpdate && !model.isLoadingWorkspacePreview && !model.isEditingImageProtection
            && !model.isAnalyzingRecommendation
    }

    func start(observing model: AppModel) {
        self.model = model
        previousOptions = model.options
        model.objectWillChange.sink { [weak self] _ in
            self?.scheduleUpdate()
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.warmup?.cancel()
                self?.benchmark?.cancel()
                self?.reload?.cancel()
                self?.observation?.cancel()
            }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: CoreMLUpscaleRunner.memoryRecovered)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.selected = nil
                self?.scheduleUpdate()
            }.store(in: &subscriptions)
        refresh()
        scheduleUpdate()
    }

    private func refresh() {
        guard !running else { return }
        reload?.cancel()
        reload = Task { [weak self] in
            let stored = await Task.detached(priority: .utility) { BenchmarkStore().load() }.value
            guard !Task.isCancelled, let self, !self.running else { return }
            self.install(stored)
        }
    }

    private func scheduleUpdate() {
        guard observation == nil else { return }
        // objectWillChange is sent before the new recipe or busy flag is set.
        observation = Task { [weak self] in
            guard let self, let model = self.model else { return }
            self.observation = nil
            if self.previousOptions != model.options {
                self.previousOptions = model.options
                if model.mode.expectsImages { model.refreshImageUpscaleEstimate() }
                else { model.refreshVideoUpscaleEstimate() }
            }
            if !self.idle { self.benchmark?.cancel() }
            self.selectModel()
        }
    }

    private func selectModel() {
        let url = warmURL
        guard selected != url else { return }
        selected = url
        warmup?.cancel()
        guard let url else { return }
        // Utility remains below interactive work. Background QoS can starve
        // an on-device first compilation for minutes under load, occupying
        // the one reservation shared with a subsequent explicit benchmark.
        warmup = Task.detached(priority: .low) {
            try? await CoreMLUpscaleRunner.prewarm(url)
        }
    }

    private var warmURL: URL? {
        guard let model, idle, !running, model.mode.performsUpscale,
              let directory = model.toolStatus.coreMLUpscaleModels else { return nil }
        let options = model.options
        guard options.customModelName == nil, (1...4).contains(options.scale),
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
        let scale = options.model.inferenceScale(for: requested)
        let name = options.model.coreMLModelName(forInferenceScale: scale)
        return directory.appendingPathComponent(name + ".mlmodelc", isDirectory: true)
    }

    func toggleBenchmark() {
        if running {
            benchmark?.cancel()
            status = "正在取消测速…"
            return
        }
        guard let model, idle else { return }
        let tools = model.toolStatus
        reload?.cancel()
        running = true
        selectModel()
        status = "正在准备本机测试…"
        benchmark = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.benchmark = nil
                self.running = false
                self.selectModel()
            }
            do {
                let result = try await EngineBenchmark.run(tools: tools) { [weak self] stage in
                    Task { @MainActor in
                        guard let self, self.benchmark?.isCancelled == false else { return }
                        self.status = "正在测试\(stage)…"
                    }
                }
                // A completed atomic save wins a cancellation racing with the return.
                if result.canSave {
                    self.install(result)
                    self.status = "已更新本机耗时估算"
                } else {
                    self.status = "部分引擎测试失败，已保留之前的校准。请检查模型和补帧工具。"
                }
            } catch {
                self.status = Task.isCancelled ? "已取消测速，保留原有校准" : "无法完成本机校准，请检查可用空间与模型后重试。"
            }
        }
    }

    private func install(_ value: EngineBenchmarkReport?) {
        report = value
        if let model, model.aiCalibration.apply(value) { model.refreshUpscaleEstimates() }
    }
}

struct LocalPerformanceRow: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var performance: LocalPerformance

    init(model: AppModel) {
        self.model = model
        performance = model.localPerformance
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button(!performance.running ? "本机性能测试" : "取消测速") {
                    performance.toggleBenchmark()
                }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(!performance.running && (!performance.idle || !model.toolStatus.coreMLUpscaleReady))
                .accessibilityIdentifier("environment.benchmark")
                .accessibilityLabel(!performance.running ? "运行本机性能测试并校准估时" : "取消本机性能测试")
                .help("使用本机生成的测试画面，实测超分与补帧速度，更新耗时估算（⌥⌘B）")
                if performance.running {
                    ProgressView().controlSize(.small).accessibilityLabel("正在测试本机性能")
                }
            }
            if !performance.status.isEmpty {
                Text(performance.status).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("environment.benchmarkStatus")
            }
            if let report = performance.report {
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
