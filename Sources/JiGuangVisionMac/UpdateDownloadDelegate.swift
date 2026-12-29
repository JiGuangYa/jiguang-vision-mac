import Foundation
import JiGuangVisionCore
import os

/// One delegate per attempt. URLSession retains it until didCompleteWithError.
final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private struct State {
        var meter = UpdateDownloadMeter()
        var lastReport: ContinuousClock.Instant?
        var lastFraction: Double?
        var saved: Result<Void, Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let destination: URL
    private let manifestLength: Int64
    private let resuming: Bool
    private let completion: CheckedContinuation<Void, Error>
    private let progress: @MainActor @Sendable (UpdateDownloadProgress) -> Void

    init(
        destination: URL, manifestLength: Int64, resuming: Bool, completion: CheckedContinuation<Void, Error>,
        progress: @escaping @MainActor @Sendable (UpdateDownloadProgress) -> Void
    ) {
        self.destination = destination
        self.manifestLength = manifestLength
        self.resuming = resuming
        self.completion = completion
        self.progress = progress
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64
    ) {
        state.withLock { $0 = State() }
        report(bytes: fileOffset, expected: expectedTotalBytes)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        // A 206 Content-Length can describe only the remaining range.
        let partial = resuming && (downloadTask.response as? HTTPURLResponse)?.statusCode == 206
        report(bytes: totalBytesWritten, expected: partial && manifestLength > 0 ? manifestLength : totalBytesExpectedToWrite)
    }

    private func report(bytes: Int64, expected: Int64) {
        let now = ContinuousClock.now
        let value = state.withLock { state -> UpdateDownloadProgress? in
            let value = state.meter.sample(bytes: bytes, expected: expected, manifestLength: manifestLength, now: now)
            let fraction = value.fraction
            if let last = state.lastReport, last.duration(to: now) < .milliseconds(100),
               fraction != 1, abs((fraction ?? 0) - (state.lastFraction ?? 0)) < 0.005 {
                return nil
            }
            state.lastReport = now
            state.lastFraction = fraction
            return value
        }
        if let value { DispatchQueue.main.async { [progress] in progress(value) } }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The session deletes this file when the delegate returns. Save it before
        // resuming the caller, which owns cleanup even for a late cancellation.
        let result = Result {
            try Self.checkStatus(of: downloadTask.response, resuming: resuming)
            try FileManager.default.moveItem(at: location, to: destination)
        }
        state.withLock { $0.saved = result }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            completion.resume(throwing: error)
        } else {
            completion.resume(with: state.withLock { $0.saved } ?? .failure(URLError(.badServerResponse)))
        }
    }

    static func checkStatus(of response: URLResponse?, resuming: Bool = false) throws {
        guard let response = response as? HTTPURLResponse,
              UpdateDownloadPolicy.acceptsStatusCode(response.statusCode, resuming: resuming) else {
            throw URLError(.badServerResponse)
        }
    }
}
