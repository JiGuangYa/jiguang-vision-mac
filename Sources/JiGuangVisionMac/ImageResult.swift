import Foundation
import JiGuangVisionCore

/// Results belong to this launch only. Recovery retains outputs separately.
struct ImageResult: Identifiable, Sendable {
    let id = UUID()
    let input: URL
    let output: URL
    let sizing: ImageOutputSizing
    let sourceRegion: CGRect
    let completedAt: Date
    let sourceSize: ComparisonPixelSize?
    let outputSize: ComparisonPixelSize?
    var reviewModelTitle: String = ""

    var reviewLabel: String {
        [output.lastPathComponent, reviewModelTitle].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var dimensions: String {
        outputSize.map { "\($0.width)×\($0.height)" } ?? "尺寸未知"
    }
    var title: String {
        let source = sourceSize.map { "\($0.width)×\($0.height)" } ?? "尺寸未知"
        return "原图 \(source) → 结果 \(dimensions)"
    }
}

extension AppModel {
    var selectedImageResult: ImageResult? {
        guard mode.expectsImages, showsImageResults else { return nil }
        return imageResults.first { $0.id == selectedImageResultID }
    }

    func selectImageResult(_ id: UUID?) {
        selectedImageResultID = id
        if let result = selectedImageResult,
           !FileManager.default.fileExists(atPath: result.output.path) {
            alertMessage = "结果文件已不存在。可以从结果列表中移除。"
        }
    }

    func removeImageResult(_ id: UUID) {
        imageResults.removeAll { $0.id == id }
        if selectedImageResultID == id { selectedImageResultID = imageResults.first?.id }
    }

    func clearImageResults() {
        imageResults.removeAll()
        selectedImageResultID = nil
    }
}
