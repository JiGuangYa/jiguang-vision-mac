import Foundation

/// Both the diagnostic copy action and the observable cache use the same
/// process-wide decision. A runner must see its token in the cache file name
/// before invoking either copy action on a supplied application bundle.
struct GUISmokeSession: Sendable {
    static let current = Self(
        root: ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"],
        arguments: CommandLine.arguments
    )

    let diagnosticPasteboardName: String
    let cacheCountsURL: URL

    init?(root: String?, arguments: [String]) {
        let prefix = "--jgv-ui-smoke-token="
        let tokens = arguments.filter { $0.hasPrefix(prefix) }
        guard let root, root.hasPrefix("/"), root != "/",
              tokens.count == 1, let argument = tokens.first,
              let token = UUID(uuidString: String(argument.dropFirst(prefix.count))),
              token.uuid.6 >> 4 == 4, token.uuid.8 >> 6 == 2 else { return nil }
        diagnosticPasteboardName = "com.jiguang.visionmac.diagnostics.\(token.uuidString)"
        cacheCountsURL = URL(fileURLWithPath: root, isDirectory: true)
            .appendingPathComponent("image-cache-counts-\(token.uuidString)")
    }
}
