import Foundation

/// The regular command parser still owns validation. Only remove --json in
/// option positions. In particular, batch-image's "--" *starts* its options.
package struct NDJSONArguments {
    package let arguments: [String]
    package let enabled: Bool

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
        let acceptsPaths = ["recommend", "models"].contains(command)
        // New value-taking options work automatically. Register switches here.
        let switches: Set<String> = [
            "--protect-text", "--tta", "--preserve-folders", "--preserve-dates", "--resume",
            "--deblock", "--deband", "--dedupe", "--strip-metadata", "--keep-location",
            "--no-subtitles", "--replace", "--show"
        ]
        while let token = rest.popFirst() {
            let isPath = inBatchPaths || positional > 0 || acceptsPaths
            if token == "--json", !(isPath && FileManager.default.fileExists(atPath: token)) {
                json = true
                continue
            }
            parsed.append(token)
            if inBatchPaths {
                if token == "--" { inBatchPaths = false }
            } else if positional > 0 {
                positional -= 1
            } else if !acceptsPaths, token.hasPrefix("--"), !switches.contains(token), let value = rest.popFirst() {
                parsed.append(value)
            }
        }
        arguments = parsed
        enabled = json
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
    }

    private let lock = NSLock()
    private let command: String
    private let destination: FileHandle
    private var sequence = 0
    private var fraction = 0.0
    private var total: Int?
    private var singleInput: String?
    private var succeeded = 0
    private var failed = 0
    private var ended = false

    package init(command: String, destination: FileHandle = .standardOutput) {
        self.command = command
        self.destination = destination
    }

    package func beginProcessing(_ inputs: [URL]) {
        lock.withLock {
            total = inputs.count
            singleInput = inputs.count == 1 ? inputs[0].path : nil
            write(Event(event: "start", input: singleInput, total: inputs.count))
        }
    }

    package func progress(_ update: ProgressUpdate) {
        lock.withLock {
            let input = update.input?.path ?? singleInput
            fraction = max(fraction, update.fraction)
            switch update.kind {
            case .completedFile:
                // The processor's completedFile contract carries the committed
                // path as detail, also used by the GUI's recovery checkpoint.
                succeeded += 1
                write(Event(event: "result", input: input, output: update.detail, status: "succeeded", fraction: fraction))
            case .failedFile:
                failed += 1
                write(Event(event: "result", input: input, status: "failed", fraction: fraction,
                            code: "file_failed", message: update.detail))
            case .stage, .log, .workingDirectory:
                let kind = update.kind == .stage ? "progress" : (update.kind == .log ? "log" : "working_directory")
                write(Event(event: kind, input: input, fraction: fraction, stage: update.stage, detail: update.detail))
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
                if let singleInput, exitCode != 130, succeeded + failed == 0 {
                    failed += 1
                    write(Event(event: "result", input: singleInput, status: "failed",
                                code: "file_failed", message: message))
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
            // A broken output stream cannot carry diagnostics or a partial
            // human-readable line. Don't interrupt the media commit boundary.
            ended = true
        }
    }
}
