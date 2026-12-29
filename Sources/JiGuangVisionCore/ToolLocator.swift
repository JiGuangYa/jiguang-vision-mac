import Foundation

public enum ToolLocator {
    private static let requiredGenerativeModelNames = [
        "VOSRSD2Encoder",
        "VOSRDINOv2BLayer8",
        "VOSRDiT05BOneStep",
        "VOSRLightDecoderExport",
    ]

    private static var userApplicationSupport: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    public static func discover() -> ToolchainStatus {
        discover(environment: ProcessInfo.processInfo.environment, applicationSupport: userApplicationSupport)
    }

    package static func discover(
        environment: [String: String],
        applicationSupport: @autoclosure () -> URL?
    ) -> ToolchainStatus {
        // Do not even resolve the user's Library in a fixture or UI test.
        let smokeRoot = environment["JGV_UI_SMOKE_TEST_ROOT"] ?? ""
        let isolated = environment["JGV_ISOLATED_TOOL_DISCOVERY"] == "1" || !smokeRoot.isEmpty
        let roots = resourceRoots(environment: environment, isolated: isolated)
        func firstRoot(_ name: String) -> URL? {
            roots.lazy.map { $0.appendingPathComponent(name, isDirectory: true) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }
        let toolsRoot = firstRoot("tools")
        let modelRoot = firstRoot("models")
        var paths = environment["PATH"]?.split(separator: ":").map(String.init) ?? []
        if !isolated { paths += ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] }

        var candidates: [URL] = []
        if let override = environment["JGV_GENERATIVE_MODELS_DIR"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        if isolated {
            if !smokeRoot.isEmpty {
                let support = URL(fileURLWithPath: smokeRoot, isDirectory: true)
                    .appendingPathComponent("Library/Application Support", isDirectory: true)
                candidates.append(modelDirectories(in: support).current)
            }
            candidates += roots.map { $0.appendingPathComponent("models/vosr-coreml", isDirectory: true) }
        } else {
            if let resourceURL = Bundle.main.resourceURL {
                candidates.append(resourceURL.appendingPathComponent("models/vosr-coreml", isDirectory: true))
            }
            if let support = applicationSupport() {
                let (current, legacy) = modelDirectories(in: support)
                candidates += [current, legacy]
            }
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            candidates.append(cwd.appendingPathComponent("vendor/models/vosr-coreml", isDirectory: true))
        }

        let customStore = CustomModelStore(environment: environment)
        let customRecords = (try? customStore.list()) ?? []
        let customAvailability = Dictionary(customRecords.map { record in
            let directory = customStore.directory(for: record)
            let param = directory.appendingPathComponent("\(record.name).param")
            let bin = directory.appendingPathComponent("\(record.name).bin")
            let available = FileManager.default.fileExists(atPath: param.path)
                && FileManager.default.fileExists(atPath: bin.path)
                && ((try? FileManager.default.attributesOfItem(atPath: param.path)[.size] as? NSNumber)?.int64Value == record.paramBytes)
                && ((try? FileManager.default.attributesOfItem(atPath: bin.path)[.size] as? NSNumber)?.int64Value == record.binBytes)
            return (record.name, available)
        }, uniquingKeysWith: { first, _ in first })
        return ToolchainStatus(
            ffmpeg: executable(at: toolsRoot?.appendingPathComponent("ffmpeg")) ?? findExecutable(named: "ffmpeg", in: paths),
            ffprobe: executable(at: toolsRoot?.appendingPathComponent("ffprobe")) ?? findExecutable(named: "ffprobe", in: paths),
            realESRGAN: executable(at: toolsRoot?.appendingPathComponent("realesrgan-ncnn-vulkan")),
            realESRGANModels: directory(at: modelRoot?.appendingPathComponent("realesrgan")),
            rife: executable(at: toolsRoot?.appendingPathComponent("rife-ncnn-vulkan")),
            rifeModel: directory(at: modelRoot?.appendingPathComponent("rife-v4.6")),
            coreMLUpscaleModels: environment["JGV_DISABLE_COREML_UPSCALE"] == "1"
                ? nil : directory(at: modelRoot?.appendingPathComponent("coreml")),
            generativeModels: candidates.first(where: generativeModelsAreComplete),
            customModels: customRecords,
            customModelFilesAvailable: customAvailability
        )
    }

    private static func modelDirectories(in support: URL) -> (current: URL, legacy: URL) {
        (
            support.appendingPathComponent("JiGuang Vision Mac/models/vosr-coreml", isDirectory: true),
            support.appendingPathComponent("SnowLeopard Vision Mac/models/vosr-coreml", isDirectory: true)
        )
    }

    package static func migrateLegacyGenerativeModelsIfNeeded(in applicationSupport: URL? = nil) {
        guard let support = applicationSupport ?? userApplicationSupport else { return }
        let (current, legacy) = modelDirectories(in: support)
        guard !FileManager.default.fileExists(atPath: current.path),
              generativeModelsAreComplete(at: legacy) else { return }
        do {
            try FileManager.default.createDirectory(
                at: current.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.moveItem(at: legacy, to: current)
        } catch {
            // The legacy candidate remains discoverable if a file provider,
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

    private static func resourceRoots(environment: [String: String], isolated: Bool) -> [URL] {
        var roots: [URL] = []
        if let resourceURL = Bundle.main.resourceURL {
            roots.append(resourceURL)
        }
        if let override = environment["JGV_RESOURCES_DIR"], !override.isEmpty {
            roots.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        if let executable = ProcessInfo.processInfo.arguments.first, !executable.isEmpty {
            roots.append(URL(fileURLWithPath: executable).standardizedFileURL.deletingLastPathComponent())
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        // Prefer the last verified self-contained app when a developer runs a
        // SwiftPM CLI from an iCloud-backed checkout. File Provider may leave
        // vendor weights as dataless placeholders, while build-app materializes
        // and verifies every packaged tool and model.
        if !isolated {
            roots.append(cwd.appendingPathComponent("dist/JiGuang Vision.app/Contents/Resources", isDirectory: true))
        }
        roots.append(cwd.appendingPathComponent("vendor", isDirectory: true))
        if !isolated { roots.append(cwd) }
        return roots
    }

    private static func findExecutable(named name: String, in paths: [String]) -> URL? {
        for directory in paths {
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
