import Foundation
import JiGuangVisionCore

@MainActor
func runCustomModelTests(into failures: inout [String]) async {
    SelfTest.check((try? CustomModelStore.cleanedName("  demo/模型\u{202e}\u{0007}  ")) == "demo模型",
                   "自定义模型名称清洗路径、控制字符和反向书写标记", into: &failures)
    SelfTest.check((try? CustomModelStore.cleanedName("")) == nil,
                   "自定义模型拒绝空名称", into: &failures)
    var options = ProcessingOptions(scale: 2, customModelName: "missing-model")
    let encoded = try? JSONEncoder().encode(options)
    let decoded = encoded.flatMap { try? JSONDecoder().decode(ProcessingOptions.self, from: $0) }
    SelfTest.check(decoded?.customModelName == "missing-model" && decoded?.model == options.model,
                   "自定义模型设置可编码并保留内置模型字段", into: &failures)
    options.customModelName = nil
    SelfTest.check(options.currentModel.isCustom == false && options.currentModel.name == options.model.rawValue,
                   "nil 自定义模型选择保持内置模型", into: &failures)

    let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jgv-custom-selftest-\(UUID().uuidString)")
    let source = root.appendingPathComponent("source", isDirectory: true)
    let storeRoot = root.appendingPathComponent("store", isDirectory: true)
    let fileManager = FileManager.default
    try? fileManager.createDirectory(at: source, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }
    let param = source.appendingPathComponent("mine.param")
    let bin = source.appendingPathComponent("mine.bin")
    let graph = "7767517\n2 2\nInput in 0 1 data\nConvolution conv 1 1 data output 0=3 1=1 5=1 6=9\n"
    try? Data(graph.utf8).write(to: param)
    try? Data(repeating: 0, count: 64).write(to: bin)
    let store = CustomModelStore(rootURL: storeRoot)
    do {
        let imported = try await store.importModels(from: [param], validateInference: false)
        let record = imported[0]
        SelfTest.check(record.name == "mine" && record.nativeScale == 1 &&
                       fileManager.fileExists(atPath: store.directory(for: record).appendingPathComponent("mine.param").path),
                       "参数图解析倍率、成对导入和原子落盘", into: &failures)
        do { _ = try await store.importModels(from: [param], validateInference: false); SelfTest.check(false, "重复名称拒绝", into: &failures) }
        catch { SelfTest.check(error.localizedDescription.contains("已存在"), "重复名称拒绝并提示替换", into: &failures) }
        let renamed = try store.rename(named: "mine", to: "清洗/后的模型")
        SelfTest.check(renamed.name == "清洗后的模型" &&
                       fileManager.fileExists(atPath: store.directory(for: renamed).appendingPathComponent("清洗后的模型.param").path) &&
                       (try? store.validateIntegrity(named: renamed.name)) != nil,
                       "重命名同步文件名并保留完整性校验", into: &failures)
        try? Data([1]).write(to: store.directory(for: renamed).appendingPathComponent("清洗后的模型.bin"))
        do { _ = try store.validateIntegrity(named: renamed.name); SelfTest.check(false, "文件被改动后拒绝", into: &failures) }
        catch { SelfTest.check(error.localizedDescription.contains("重新导入"), "文件被改动后拒绝并建议重新导入", into: &failures) }
    } catch {
        SelfTest.check(false, "参数图解析倍率、成对导入和原子落盘：\(error)", into: &failures)
    }
    do {
        let invalid = source.appendingPathComponent("bad.pth")
        try Data(repeating: 0, count: 4).write(to: invalid)
        do { _ = try await store.importModels(from: [invalid], validateInference: false); SelfTest.check(false, "非 ncnn 格式拒绝", into: &failures) }
        catch { SelfTest.check(error.localizedDescription.contains("ncnn"), "非 ncnn 格式拒绝并说明转换要求", into: &failures) }
        let lonely = source.appendingPathComponent("lonely.param")
        try Data(graph.utf8).write(to: lonely)
        do { _ = try await store.importModels(from: [lonely], validateInference: false); SelfTest.check(false, "缺失 bin 拒绝", into: &failures) }
        catch { SelfTest.check(error.localizedDescription.contains("bin"), "缺失 bin 拒绝并说明缺失文件", into: &failures) }
    } catch { SelfTest.check(false, "自定义模型拒绝路径异常：\(error)", into: &failures) }
    do {
        let cancelled = Task { () -> Bool in
            do { _ = try await store.importModels(from: [param], validateInference: false); return false }
            catch is CancellationError { return true }
            catch { return true }
        }
        cancelled.cancel()
        SelfTest.check(await cancelled.value && (try? store.list().contains(where: { $0.name == "cancelled" })) != true,
                       "导入取消不留下半个模型", into: &failures)
    }
    let missingOptions = ProcessingOptions(scale: 1, customModelName: "gone")
    let oldJSON = Data("{\"scale\":2,\"model\":\"realesrgan-x4plus\",\"customModelName\":\"gone\"}".utf8)
    let oldDecoded = try? JSONDecoder().decode(ProcessingOptions.self, from: oldJSON)
    SelfTest.check(oldDecoded?.customModelName == "gone", "旧设置保留缺失模型名称", into: &failures)
    SelfTest.check(missingOptions.currentModel.isCustom && missingOptions.currentModel.name == "gone",
                   "缺失模型设置解码后仍保留并指向原名称", into: &failures)
    let session = PendingProcessingSession(mode: .imageUpscale, options: missingOptions, remainingInputs: [])
    let sessionRoundTrip = (try? JSONEncoder().encode(session)).flatMap { try? JSONDecoder().decode(PendingProcessingSession.self, from: $0) }
    SelfTest.check(sessionRoundTrip?.options.customModelName == "gone", "续跑记录保留缺失模型引用", into: &failures)
}
