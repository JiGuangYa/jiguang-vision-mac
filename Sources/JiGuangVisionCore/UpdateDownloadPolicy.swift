import Foundation

public enum UpdateDownloadPolicy {
    /// Retry a rejected range as a fresh GET within the same four-attempt
    /// budget. Never treat the error body as a successful archive.
    package static func retry(
        after error: any Error, attempt: Int, resuming: Bool, status: Int?
    ) -> (delay: Duration, resumeData: Data?)? {
        guard let delay = retryDelay(afterAttempt: attempt) else { return nil }
        if resuming, status == 416, (error as? URLError)?.code == .badServerResponse || isRetryable(error) {
            return (delay, nil)
        }
        if let status, !acceptsStatusCode(status, resuming: resuming) { return nil }
        guard isRetryable(error) else { return nil }
        let data = (error as? URLError)?.downloadTaskResumeData
        return (delay, data?.isEmpty == false ? data : nil)
    }

    package static func secondsUntilRetry(
        deadline: ContinuousClock.Instant, now: ContinuousClock.Instant
    ) -> Int {
        guard now < deadline else { return 0 }
        return Int((now.duration(to: deadline) / .seconds(1)).rounded(.up))
    }

    public static func isRetryable(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .networkConnectionLost, .timedOut, .notConnectedToInternet,
             .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    /// Attempts are numbered from 1; the fourth failure ends the download.
    public static func retryDelay(afterAttempt attempt: Int) -> Duration? {
        switch attempt {
        case 1: return .seconds(5)
        case 2: return .seconds(15)
        case 3: return .seconds(45)
        default: return nil
        }
    }

    public static func acceptsStatusCode(_ statusCode: Int, resuming: Bool) -> Bool {
        statusCode == 200 || (resuming && statusCode == 206)
    }
}
