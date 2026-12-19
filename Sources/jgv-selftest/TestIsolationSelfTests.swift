import Foundation
import JiGuangVisionCore

final class InMemorySettingsBackend: SettingsBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    func data(forKey key: String) -> Data? { lock.withLock { values[key] as? Data } }
    func doubles(forKey key: String) -> [String: Double]? { lock.withLock { values[key] as? [String: Double] } }
    func set(_ value: Data, forKey key: String) { lock.withLock { values[key] = value } }
    func set(_ value: [String: Double], forKey key: String) { lock.withLock { values[key] = value } }
    func removeObject(forKey key: String) { lock.withLock { values[key] = nil } }
}

extension SelfTest {
    static func runTestIsolationTests(into failures: inout [String]) {
        let manager = FileManager.default
        let support = manager.temporaryDirectory.appendingPathComponent("jgv-support-\(UUID())", isDirectory: true)
        let legacy = support.appendingPathComponent("SnowLeopard Vision Mac/models/vosr-coreml", isDirectory: true)
        let current = support.appendingPathComponent("JiGuang Vision Mac/models/vosr-coreml", isDirectory: true)
        let packages = [
            "VOSRSD2Encoder.mlpackage", "VOSRDINOv2BLayer8.mlpackage",
            "VOSRDiT05BOneStep.mlpackage", "VOSRLightDecoderExport.mlpackage",
        ]
        func intact(_ root: URL) -> Bool {
            packages.allSatisfy { name in
                (try? Data(contentsOf: root.appendingPathComponent("\(name)/sentinel"))) == Data(name.utf8)
            }
        }

        do {
            try manager.createDirectory(at: support, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: support) }
            for name in packages {
                let package = legacy.appendingPathComponent(name, isDirectory: true)
                try manager.createDirectory(at: package, withIntermediateDirectories: true)
                try Data(name.utf8).write(to: package.appendingPathComponent("sentinel"))
            }

            let found = ToolLocator.discover(environment: [:], applicationSupport: support)
            check(found.generativeModels == legacy && intact(legacy), "工具发现保留旧模型和全部哨兵，仍能使用旧目录", into: &failures)
            check(!manager.fileExists(atPath: support.appendingPathComponent("JiGuang Vision Mac").path),
                  "工具发现不创建新模型目录或其父目录", into: &failures)

            ToolLocator.migrateLegacyGenerativeModelsIfNeeded(in: support)
            let migrated = ToolLocator.discover(environment: [:], applicationSupport: support)
            check(migrated.generativeModels == current && intact(current) && !manager.fileExists(atPath: legacy.path),
                  "显式迁移后从新目录发现完整模型和全部哨兵", into: &failures)

            var resolvedUserSupport = false
            func userSupport() -> URL {
                resolvedUserSupport = true
                return support
            }
            let environment = ProcessInfo.processInfo.environment
            _ = ToolLocator.discover(environment: environment, applicationSupport: userSupport())
            check(environment["JGV_ISOLATED_TOOL_DISCOVERY"] == "1" && !resolvedUserSupport,
                  "自检入口启用隔离，工具发现不解析用户的 Application Support", into: &failures)
            resolvedUserSupport = false
            _ = ToolLocator.discover(environment: ["JGV_UI_SMOKE_TEST_ROOT": support.path], applicationSupport: userSupport())
            check(!resolvedUserSupport, "界面测试发现不解析用户的 Application Support", into: &failures)
        } catch {
            failures.append("工具发现隔离夹具：\(error.localizedDescription)")
        }
    }
}
