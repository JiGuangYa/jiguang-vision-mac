import Darwin
import Foundation

/// The regular command parser still owns validation. Only remove --json in
/// option positions. In particular, batch-image's "--" *starts* its options.
package struct NDJSONArguments {
    package let arguments: [String]
    package let enabled: Bool
    package let keepsSegments: Bool

    // Keep the preliminary --preset / --model lookups on the same option
    // boundaries as the parser, including values which look like switches.
    private static let switches: Set<String> = Set([
        "--protect-text", "--tta", "--preserve-folders", "--preserve-dates", "--resume",
        "--deblock", "--deband", "--dedupe", "--strip-metadata", "--keep-location",
        "--no-subtitles", "--replace", "--show", "--protect-faces",
        "--left-deblock", "--right-deblock", "--left-deband", "--right-deband"
    ]).union(VideoGeometryArguments.switches)
    private static let literalValues: Set<String> = ["--output", "--name-template", "--preset"]

    package static func optionIndex(_ flag: String, in options: [String]) -> Int? {
        var index = 0
        while index < options.count {
            if options[index] == flag { return index }
            index += switches.contains(options[index]) ? 1 : 2
        }
        return nil
    }

    package init(_ tokens: [String]) {
        var rest = tokens[...]
        var json = false
        while rest.first == "--json" {
            json = true
            rest.removeFirst()
        }
        guard let command = rest.popFirst() else {
            arguments = []
            enabled = json
            keepsSegments = false
            return
        }
        var parsed = [command]
        var inBatchPaths = command == "batch-image"
        var positional = switch command {
        case "image", "video-upscale", "interpolate", "enhance", "compare", "compare-engines",
             "probe", "install-generative-models": 1
        case "audit-image", "audit-video": 2
        default: 0
        }
        var resume = false
        while let token = rest.popFirst() {
            let modelPath = command == "models" && parsed.dropFirst().first == "import"
            if token == "--json" {
                // A literal batch input may itself be a directory named
                // "--json". Never let that directory disable models list,
                // models remove or an option following the delimiter.
                // In a fixed-arity command a following input can also begin
                // with "--". An existing "--json" directory is only a legal
                // source for the installer, model import or batch discovery.
                var directory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: token, isDirectory: &directory)
                let required = positional > 0 && (json || rest.count < positional ||
                    rest.prefix(positional).contains { $0.hasPrefix("--") && !FileManager.default.fileExists(atPath: $0) })
                let pathPosition = inBatchPaths || modelPath ||
                    (required && (!directory.boolValue || command == "install-generative-models"))
                let literalName = command == "models" && parsed == ["models", "remove"]
                    && json && rest.isEmpty
                if !literalName && !(pathPosition && exists) {
                    json = true
                    continue
                }
            }
            parsed.append(token)
            if inBatchPaths {
                if token == "--" { inBatchPaths = false }
            } else if positional > 0 {
                positional -= 1
            } else if command != "models", command != "recommend", token.hasPrefix("--") {
                if token == "--resume" { resume = true }
                // --json cannot be a number or an enum value. In particular
                // a trailing flag on an incomplete command must select NDJSON
                // for the parser's missing-value error.
                if !Self.switches.contains(token), let value = rest.first,
                   value != "--json" || Self.literalValues.contains(token) {
                    parsed.append(rest.removeFirst())
                }
            }
        }
        arguments = parsed
        enabled = json
        keepsSegments = resume && ["video-upscale", "interpolate", "enhance"].contains(command)
    }
}

/// One synchronous critical section orders sequence numbers, counters and the
/// actual writes, even when the processor calls back from several workers.
/// No stdio buffering or pending asynchronous writes at process exit.
package final class NDJSONStream: @unchecked Sendable {
    private struct Value: Encodable {
        let value: any Encodable
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }

    private struct Event: Encodable {
        let schema = 1
        var sequence = 0
        var command = ""
        let event: String
        var input: String?
        var output: String?
        var status: String?
        var fraction: Double?
        var stage: String?
        var detail: String?
        var code: String?
        var message: String?
        var total: Int?
        var attempted: Int?
        var succeeded: Int?
        var failed: Int?
        var exitCode: Int32?
        var data: [String: Value]?
        var videoRange: VideoRangePosition?
    }

    private let lock = NSLock()
    private let command: String
    private let destination: FileHandle
    private var sequence = 0
    private var fraction = 0.0
    private var total: Int?
    private var singleInput: String?
    private var ranges: [VideoRange] = []
    private var succeeded = 0
    private var failed = 0
    private var ended = false
    private var broken = false
    private var onWriteFailure: (@Sendable () -> Void)?

    package init(command: String, destination: FileHandle = .standardOutput) {
        self.command = command
        self.destination = destination
        // A reader may stop at any event, including while a queue owns
        // staging files. Limit SIGPIPE suppression to this descriptor.
        _ = fcntl(destination.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    package var writeFailed: Bool { lock.withLock { broken } }

    package func cancelOnWriteFailure(_ cancel: @escaping @Sendable () -> Void) {
        let alreadyBroken = lock.withLock {
            if !ended { onWriteFailure = cancel }
            return broken
        }
        if alreadyBroken { cancel() }
    }

    package func cancelling() {
        lock.withLock {
            write(Event(event: "cancelling", input: singleInput, fraction: fraction, message: "正在取消并清理临时文件…"))
        }
    }

    package func beginProcessing(_ inputs: [URL], ranges: [VideoRange] = []) {
        lock.withLock {
            singleInput = inputs.count == 1 ? inputs[0].path : nil
            self.ranges = singleInput == nil ? [] : ranges
            total = max(inputs.count, self.ranges.count)
            write(Event(event: "start", input: singleInput, total: total))
        }
    }

    private var nextClip: VideoRangePosition? {
        let index = succeeded + failed
        guard ranges.indices.contains(index) else { return nil }
        return VideoRangePosition(range: ranges[index], index: index, count: ranges.count)
    }

    package func progress(_ update: ProgressUpdate) {
        lock.withLock {
            guard !ended else { return }
            let input = update.input?.path ?? singleInput
            let clip = update.videoRange ?? nextClip
            fraction = max(fraction, update.fraction)
            switch update.kind {
            case .completedFile:
                // The processor's completedFile contract carries the committed
                // path as detail, also used by the GUI's recovery checkpoint.
                succeeded += 1
                write(Event(event: "result", input: input, output: update.detail, status: "succeeded", fraction: fraction,
                            videoRange: clip))
            case .failedFile:
                failed += 1
                write(Event(event: "result", input: input, status: "failed", fraction: fraction,
                            code: "file_failed", message: update.detail, videoRange: clip))
            case .stage, .log, .workingDirectory:
                let kind = update.kind == .stage ? "progress" : (update.kind == .log ? "log" : "working_directory")
                write(Event(event: kind, input: input, fraction: fraction, stage: update.stage, detail: update.detail,
                            videoRange: clip))
            }
        }
    }

    /// Command-specific structured values live under data. A new command can
    /// also supply an Encodable report directly as a field.
    package func result(_ fields: [String: any Encodable], input: URL? = nil, output: URL? = nil) {
        lock.withLock {
            write(Event(event: "result", input: input?.path, output: output?.path,
                        status: "succeeded", data: fields.mapValues(Value.init)))
        }
    }

    package func warning(_ message: String) {
        lock.withLock { write(Event(event: "warning", message: message)) }
    }

    package func finish(exitCode: Int32 = 0, code: String? = nil, message: String? = nil) {
        lock.withLock {
            guard !ended else { return }
            if let message {
                // process(single:) throws on media failure instead of emitting failedFile.
                if let singleInput, exitCode != 130, succeeded + failed < (total ?? 0) {
                    let clip = nextClip
                    failed += 1
                    write(Event(event: "result", input: singleInput, status: "failed",
                                code: "file_failed", message: message, videoRange: clip))
                }
                write(Event(event: exitCode == 130 ? "cancelled" : "error", input: singleInput,
                            code: code, message: message, exitCode: exitCode))
            }
            var summary = Event(event: "summary", total: total, exitCode: exitCode)
            if total != nil {
                summary.attempted = succeeded + failed
                summary.succeeded = succeeded
                summary.failed = failed
            }
            write(summary)
            ended = true
            onWriteFailure = nil
        }
    }

    private func write(_ event: Event) {
        guard !ended else { return }
        sequence += 1
        var line = event
        line.command = command
        line.sequence = sequence
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        do {
            var bytes = try encoder.encode(line)
            bytes.append(0x0a)
            try destination.write(contentsOf: bytes)
        } catch {
            // Cancellation handlers may themselves emit progress. Never
            // invoke them under this lock or unwind a commit callback.
            broken = true
            ended = true
            if let cancel = onWriteFailure { DispatchQueue.global().async(execute: cancel) }
            onWriteFailure = nil
        }
    }
}
