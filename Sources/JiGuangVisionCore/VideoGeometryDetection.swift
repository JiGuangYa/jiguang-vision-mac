import Foundation

/// Sample the whole source once, independently of the selected ranges, so a
/// cut, a short trial and the same instant in the full movie use one canvas.
extension MediaProcessor {
    package func resolveVideoGeometry(
        _ input: URL, probe: MediaProbe, settings: VideoGeometry, ffmpeg: URL
    ) async throws -> VideoGeometryPlan? {
        guard settings != .init() else { return nil }
        let plan = try VideoGeometryPlan(probe: probe, geometry: settings)
        guard settings.crop == .automatic else { return plan }
        let count = min(7, max(0, probe.frameCount))
        guard count >= 3, probe.duration.isFinite, probe.duration > 0 else { return plan }
        let filters = plan.orientationFilters + [
            "format=yuv420p", "cropdetect=limit=24:round=2:reset=1:skip=0", "signalstats", "metadata=print:file=-"
        ]
        var samples: [VideoMargins] = []
        let delay = probe.videoStartTime - probe.containerStartTime
        var seen: Set<Double> = []
        for index in 0..<count {
            try checkCancellation()
            // Seek at a frame boundary, not halfway through the last exposure
            // of a very short movie. Never vote with the same VFR frame twice.
            let share = (Double(index) + 0.5) / Double(count)
            let time: Double
            if let times = probe.source.timeline?.timestamps, let first = times.first {
                let target = first + probe.duration * share
                time = (times.last { $0 <= target } ?? first) - probe.containerStartTime
            } else {
                time = delay + floor(Double(probe.frameCount) * share) / probe.fps
            }
            guard time.isFinite, seen.insert(time).inserted else { continue }
            do {
                let output = try await runner.run(executable: ffmpeg, arguments: [
                    "-nostdin", "-hide_banner", "-v", "error", "-noautorotate", "-threads:v", "2",
                    "-ss", Self.decimalArgument(max(0, time - 0.000_1)), "-i", input.path,
                    "-map", "0:v:\(probe.source.streamOrdinal)", "-an", "-sn", "-vf", filters.joined(separator: ","),
                    "-frames:v", "1", "-f", "null", "-"
                ], maximumCapturedOutputBytes: 65536, separatesStandardError: true)
                if let sample = VideoBorderDetection.sample(output, width: plan.canvasWidth, height: plan.canvasHeight) {
                    samples.append(sample)
                }
            } catch {
                try rethrowIfCancelled(error)
                try checkCancellation()
                // A missing filter or an undecodable sample is not evidence
                // of a border. Do not reuse a crop from a partial scan.
                return plan
            }
        }
        try checkCancellation()
        guard let detected = VideoBorderDetection.consensus(samples, width: plan.canvasWidth, height: plan.canvasHeight)
        else { return plan }
        return try VideoGeometryPlan(probe: probe, geometry: settings, detected: detected)
    }
}

package enum VideoBorderDetection {
    package static func sample(_ text: String, width: Int, height: Int) -> VideoMargins? {
        // x1...y2 are inclusive and precede cropdetect's macroblock rounding.
        var fields: [String: Int] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("frame:"), !fields.isEmpty { break }
            let pair = line.split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0].hasPrefix("lavfi."), let value = Int(pair[1]) {
                fields[String(pair[0])] = value
            }
        }
        guard let light = fields["lavfi.signalstats.YHIGH"], light > 24,
              let x1 = fields["lavfi.cropdetect.x1"], let x2 = fields["lavfi.cropdetect.x2"],
              let y1 = fields["lavfi.cropdetect.y1"], let y2 = fields["lavfi.cropdetect.y2"],
              x1 >= 0, x1 < x2, x2 < width, y1 >= 0, y1 < y2, y2 < height else { return nil }
        return VideoMargins(top: y1, right: width - 1 - x2, bottom: height - 1 - y2, left: x1)
    }

    package static func consensus(_ samples: [VideoMargins], width: Int, height: Int) -> VideoMargins? {
        guard samples.count >= 3 else { return nil }
        // Vote on opposite edges together. A subtitle in one bar or a single
        // cut may perturb one observation. If multiple shots really extend
        // past a proposed crop, retain that axis instead of cutting content.
        func edges(_ first: KeyPath<VideoMargins, Int>, _ second: KeyPath<VideoMargins, Int>, length: Int) -> (Int, Int) {
            let pairs = samples.map { ($0[keyPath: first], $0[keyPath: second]) }
            let a = pairs.map(\.0).sorted()[pairs.count / 2]
            let b = pairs.map(\.1).sorted()[pairs.count / 2]
            let stable = pairs.filter { abs($0.0 - a) <= 2 && abs($0.1 - b) <= 2 }
            guard stable.count * 3 >= pairs.count * 2, stable.count >= 3,
                  pairs.count(where: { $0.0 + 2 < a || $0.1 + 2 < b }) <= 1,
                  a + b <= length / 2, abs(a - b) <= max(4, length / 12),
                  let low = stable.map(\.0).min(), let high = stable.map(\.1).min() else { return (0, 0) }
            return (low >= 2 ? low : 0, high >= 2 ? high : 0)
        }
        let vertical = edges(\.top, \.bottom, length: height)
        let horizontal = edges(\.left, \.right, length: width)
        let result = VideoMargins(top: vertical.0, right: horizontal.1, bottom: vertical.1, left: horizontal.0)
        return result == VideoMargins() ? nil : result
    }
}
