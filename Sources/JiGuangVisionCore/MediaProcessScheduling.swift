import Foundation

extension QueueExecutionPolicy {
    /// Both pipe ends and ProcessRunner use the same launch boundary. Leave
    /// the normal command and Foundation's default process QoS untouched.
    @discardableResult
    func configure(_ process: Process, executable: URL, arguments: [String]) -> [String] {
        let effective = mediaArguments(executable: executable, arguments: arguments)
        process.executableURL = executable
        process.arguments = effective
        if self == .energySaving { process.qualityOfService = .utility }
        Self.observe?(.launch, process.qualityOfService.rawValue)
        return effective
    }

    package func mediaArguments(executable: URL, arguments: [String]) -> [String] {
        guard self == .energySaving else { return arguments }
        if executable.lastPathComponent == "ffprobe" { return ["-threads", "1"] + arguments }
        guard executable.lastPathComponent == "ffmpeg", let lastInput = arguments.lastIndex(of: "-i") else {
            return arguments // Includes encoder help and tools with unrelated -i options.
        }

        // FFmpeg resets per-file options at each -i and output. The only
        // multi-output route (batch resize) submits one file in this mode.
        // A dump_attachment invocation may have no output at all.
        var result = ["-filter_threads", "1", "-filter_complex_threads", "1"]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "-threads:v" || argument == "-threads" {
                index += 2  // Replace the rawvideo and large-frame limits.
                continue
            }
            if argument == "-i" || (index == arguments.count - 1 && index > lastInput + 1) {
                result += ["-threads", "1"]
            }
            result.append(argument)
            index += 1
        }
        // x265 also has a worker pool independent of FFmpeg frame threads.
        // Keep the existing HDR signalling, profile, preset and rate control.
        if let codec = result.firstIndex(of: "-c:v"), codec + 1 < result.count, result[codec + 1] == "libx265" {
            let limit = "pools=1:frame-threads=1"
            if let parameters = result.firstIndex(of: "-x265-params"), parameters + 1 < result.count {
                result[parameters + 1] += ":" + limit
            } else {
                result.insert(contentsOf: ["-x265-params", limit], at: result.count - 1)
            }
        }
        return result
    }
}
