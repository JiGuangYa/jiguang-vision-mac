import Combine

@MainActor
final class LiveProgress: ObservableObject {
    @Published var progress = 0.0
    @Published var stage = "等待开始"
    @Published var stageDetail = ""
    @Published var logLines: [String] = []
    @Published var previewStage = ""
}
