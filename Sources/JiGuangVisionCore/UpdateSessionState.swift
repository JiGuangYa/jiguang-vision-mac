import Foundation

/// UI-independent transitions shared by the panel, banner and menu. A verified
/// build remains available until a newer download also passes staging.
package struct UpdateSessionState: Sendable {
    package enum Phase: Sendable, Equatable {
        case idle
        case checking
        case available(UpdateManifest)
        case downloading(UpdateManifest, UpdateDownloadProgress)
        case preparing(UpdateManifest)
        case ready(StagedUpdate)
        case installing(StagedUpdate)
        case upToDate(version: String)
        case cannotUpdateInPlace
        case failed(manifest: UpdateManifest?, message: String)
    }

    package enum ManualAction: Equatable {
        case check
        case showCurrent
    }

    /// A retry initiated by the user can target exactly the same manifest.
    /// Keep its identity through network backoff and detached staging.
    package struct Download: Sendable, Equatable {
        package let manifest: UpdateManifest
        package let id = UUID()
    }

    package var phase: Phase = .idle
    package var isBannerDismissed = false
    package private(set) var deferredBuild: Int?
    private var download: Download?

    package init() {}

    package var isActivelyUpdating: Bool {
        switch phase {
        case .downloading, .preparing, .installing: true
        default: false
        }
    }

    package mutating func manualCheck(skippedBuild: Int?) -> ManualAction {
        switch phase {
        case .checking, .available, .downloading, .preparing, .installing:
            return .showCurrent
        case .ready(let update) where (skippedBuild ?? 0) <= update.manifest.build:
            return .showCurrent
        default:
            // A previously staged build must not mask a newer skipped offer.
            phase = .checking
            return .check
        }
    }

    package mutating func skip(ready: StagedUpdate?) -> Int? {
        guard case .available(let manifest) = phase else { return nil }
        phase = ready.map(Phase.ready) ?? .idle
        isBannerDismissed = true
        return manifest.build
    }

    package mutating func close(ready: StagedUpdate?) {
        switch phase {
        case .available(let manifest):
            deferredBuild = manifest.build
            isBannerDismissed = false
        case .ready:
            isBannerDismissed = false
        case .checking, .upToDate, .cannotUpdateInPlace, .failed:
            phase = ready.map(Phase.ready) ?? .idle
        case .idle, .downloading, .preparing, .installing:
            break
        }
    }

    package mutating func beginDownload() -> Download? {
        guard case .available(let manifest) = phase else { return nil }
        download = Download(manifest: manifest)
        phase = .downloading(manifest, UpdateDownloadProgress(bytesWritten: 0, manifestLength: manifest.length))
        isBannerDismissed = false
        return download
    }

    @discardableResult
    package mutating func report(_ progress: UpdateDownloadProgress, for request: Download) -> Bool {
        guard download == request, case .downloading = phase else { return false }
        phase = .downloading(request.manifest, progress)
        return true
    }

    package mutating func prepare(_ request: Download) -> Bool {
        guard download == request, case .downloading = phase else { return false }
        phase = .preparing(request.manifest)
        return true
    }

    /// Only an accepted result can supersede the previous verified package.
    package mutating func finish(_ update: StagedUpdate, for request: Download) -> Bool {
        guard download == request, case .preparing = phase, update.manifest == request.manifest else { return false }
        download = nil
        phase = .ready(update)
        isBannerDismissed = false
        return true
    }

    package mutating func fail(_ request: Download, message: String) -> Bool {
        guard download == request else { return false }
        download = nil
        phase = .failed(manifest: request.manifest, message: message)
        return true
    }

    package mutating func cancelDownload() -> Bool {
        let manifest: UpdateManifest
        switch phase {
        case .downloading(let current, _), .preparing(let current): manifest = current
        default: return false
        }
        download = nil
        phase = .available(manifest)
        deferredBuild = manifest.build
        isBannerDismissed = false
        return true
    }
}
