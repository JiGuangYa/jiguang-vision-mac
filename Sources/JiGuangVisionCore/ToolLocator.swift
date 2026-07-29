import Foundation

public enum ToolLocator {
    private static let requiredGenerativeModelNames = [
        "VOSRSD2Encoder",
        "VOSRDINOv2BLayer8",
        "VOSRDiT05BOneStep",
        "VOSRLightDecoderExport",
    ]

    public static func discover() -> ToolchainStatus {
        let toolsRoot = locateToolsRoot()
        let modelRoot = locateModelRoot()

        return ToolchainStatus(
            ffmpeg: executable(at: toolsRoot?.appendingPathComponent("ffmpeg")) ?? findExecutable(named: "ffmpeg"),
            ffprobe: executable(at: toolsRoot?.appendingPathComponent("ffprobe")) ?? findExecutable(named: "ffprobe"),
            realESRGAN: executable(at: toolsRoot?.appendingPathComponent("realesrgan-ncnn-vulkan")),
            realESRGANModels: directory(at: modelRoot?.appendingPathComponent("realesrgan")),
            rife: executable(at: toolsRoot?.appendingPathComponent("rife-ncnn-vulkan")),
            rifeModel: directory(at: modelRoot?.appendingPathComponent("rife-v4.6")),
            generativeModels: locateGenerativeModels()
        )
    }

    private static func locateGenerativeModels() -> URL? {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["JGV_GENERATIVE_MODELS_DIR"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        if let resourceURL = Bundle.main.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("models/vosr-coreml", isDirectory: true))
        }
        if let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let current = applicationSupport
                .appendingPathComponent("JiGuang Vision Mac", isDirectory: true)
                .appendingPathComponent("models/vosr-coreml", isDirectory: true)
            let legacy = applicationSupport
                .appendingPathComponent("SnowLeopard Vision Mac", isDirectory: true)
                .appendingPathComponent("models/vosr-coreml", isDirectory: true)
            migrateLegacyGenerativeModelsIfNeeded(from: legacy, to: current)
            candidates.append(current)
            // If migration could not complete, preserve access without changing data.
            candidates.append(legacy)
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("vendor/models/vosr-coreml", isDirectory: true))

        return candidates.first(where: generativeModelsAreComplete)
    }

    private static func migrateLegacyGenerativeModelsIfNeeded(from legacy: URL, to current: URL) {
        guard !FileManager.default.fileExists(atPath: current.path),
              generativeModelsAreComplete(at: legacy) else { return }
        do {
            try FileManager.default.createDirectory(
                at: current.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: legacy, to: current)
        } catch {
            // The legacy candidate remains available below if a file provider,
            // permissions issue, or concurrent launch prevents the migration.
        }
    }

    private static func generativeModelsAreComplete(at candidate: URL) -> Bool {
        requiredGenerativeModelNames.allSatisfy { name in
                ["mlmodelc", "mlpackage"].contains { extensionName in
                    let url = candidate.appendingPathComponent("\(name).\(extensionName)", isDirectory: true)
                    var isDirectory: ObjCBool = false
                    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                        && isDirectory.boolValue
                }
            }
    }

    private static func locateToolsRoot() -> URL? {
        candidateRoots(relativePath: "tools").first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func locateModelRoot() -> URL? {
        candidateRoots(relativePath: "models").first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func candidateRoots(relativePath: String) -> [URL] {
        var roots: [URL] = []
        if let resourceURL = Bundle.main.resourceURL {
            roots.append(resourceURL.appendingPathComponent(relativePath, isDirectory: true))
        }
        if let override = ProcessInfo.processInfo.environment["JGV_RESOURCES_DIR"], !override.isEmpty {
            roots.append(URL(fileURLWithPath: override).appendingPathComponent(relativePath, isDirectory: true))
        }
        if let executable = ProcessInfo.processInfo.arguments.first, !executable.isEmpty {
            let executableDirectory = URL(fileURLWithPath: executable).standardizedFileURL.deletingLastPathComponent()
            roots.append(executableDirectory.appendingPathComponent(relativePath, isDirectory: true))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        // Prefer the last verified self-contained app when a developer runs a
        // SwiftPM CLI from an iCloud-backed checkout. File Provider may leave
        // vendor weights as dataless placeholders, while build-app materializes
        // and verifies every packaged tool and model.
        roots.append(cwd.appendingPathComponent(
            "dist/JiGuang Vision Mac.app/Contents/Resources/\(relativePath)",
            isDirectory: true
        ))
        roots.append(cwd.appendingPathComponent("vendor/\(relativePath)", isDirectory: true))
        roots.append(cwd.appendingPathComponent(relativePath, isDirectory: true))
        return roots
    }

    private static func findExecutable(named name: String) -> URL? {
        let environmentPaths = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        let commonPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        for directory in environmentPaths + commonPaths {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
            if let executable = executable(at: url) { return executable }
        }
        return nil
    }

    private static func executable(at url: URL?) -> URL? {
        guard let url, FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    private static func directory(at url: URL?) -> URL? {
        guard let url else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return url
    }
}
