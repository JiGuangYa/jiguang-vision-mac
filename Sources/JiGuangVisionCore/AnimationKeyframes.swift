import Foundation

/// Which pictures of an animation the system engine moves between.
///
/// Animation is often drawn "on twos" or "on threes": the same picture is
/// shown two to four times. Interpolating between equal pictures gives a stop,
/// followed by a jump. Only the first picture of such a run is therefore kept
/// as a key, at its own place in the video. Longer runs are real pauses and
/// keep all their pictures.
///
/// A long video is processed in parts. A run may lie across the border of two
/// parts, so a part hands over its last key picture instead of simply its last
/// picture, and stops producing pictures there.
package struct AnimationKeyframes: Equatable, Sendable {
    /// Positions of the kept pictures in the part's list of pictures.
    package let keyPositions: [Int]
    /// Their places in the whole video.
    package let keyFrames: [Int]
    /// Pictures of this part that were left out.
    package let mergedCount: Int
    /// The last key, and where the run it belongs to begins. A pause that goes
    /// on in the next part is only recognised with its beginning.
    package let handover: Handover

    package struct Handover: Codable, Equatable, Sendable {
        package let frame: Int
        package let runStart: Int
        package init(frame: Int, runStart: Int) { self.frame = frame; self.runStart = runStart }
    }

    static let mergeableRun = 2...4

    /// - Parameters:
    ///   - frames: place in the video of every picture of this part, rising.
    ///     With a picture handed over by the previous part, that one is first.
    ///   - changed: positions in `frames` whose picture differs from the one before.
    ///   - leadingRunStart: from the previous part's handover.
    package init?(frames: [Int], changed: Set<Int>, leadingRunStart: Int?) {
        guard let last = frames.last, zip(frames, frames.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
        let starts = [0] + frames.indices.filter { $0 > 0 && changed.contains($0) }
        var positions: [Int] = []
        var runStart = frames[0]
        for (run, start) in starts.enumerated() {
            let end = run + 1 < starts.count ? starts[run + 1] : frames.count
            runStart = run == 0 ? min(leadingRunStart ?? frames[0], frames[0]) : frames[start]
            let length = (end < frames.count ? frames[end] : last + 1) - runStart
            if Self.mergeableRun.contains(length) { positions.append(start) } else { positions += start..<end }
        }
        // Merging a few accidental repeats is not worth it and may hide a
        // slow movement; then every picture stays a key.
        if (frames.count - positions.count) * 10 < frames.count { positions = Array(frames.indices) }
        keyPositions = positions
        keyFrames = positions.map { frames[$0] }
        mergedCount = frames.count - positions.count
        handover = Handover(frame: keyFrames[keyFrames.count - 1], runStart: runStart)
    }

    /// Index of the key at or before a place given as a fraction, and how far
    /// the place lies on the way to the next key.
    package func place(numerator: Int64, denominator: Int64) -> (key: Int, phase: Float) {
        var low = 0, high = keyFrames.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if Int64(keyFrames[middle]) * denominator <= numerator { low = middle } else { high = middle - 1 }
        }
        guard low + 1 < keyFrames.count else { return (low, 0) }
        let span = Int64(keyFrames[low + 1] - keyFrames[low]) * denominator
        return (low, Float(max(0, numerator - Int64(keyFrames[low]) * denominator)) / Float(span))
    }

    /// Key pairs that a cut separates. `cuts` holds positions p for a cut
    /// between the pictures p and p + 1 of this part.
    package func pairs(cutAt cuts: [Int]) -> Set<Int> {
        Set(cuts.compactMap { cut in keyPositions.lastIndex { $0 <= cut } }.filter { $0 + 1 < keyPositions.count })
    }
}
