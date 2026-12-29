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

    package var phase: Phase = .idle
    package var isBannerDismissed = false
    package private(set) var deferredBuild: Int?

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

    package mutating func beginDownload() -> UpdateManifest? {
        guard case .available(let manifest) = phase else { return nil }
        phase = .downloading(manifest, UpdateDownloadProgress(bytesWritten: 0, manifestLength: manifest.length))
        isBannerDismissed = false
        return manifest
    }

    package mutating func cancelDownload() -> Bool {
        let manifest: UpdateManifest
        switch phase {
        case .downloading(let current, _), .preparing(let current): manifest = current
        default: return false
        }
        phase = .available(manifest)
        deferredBuild = manifest.build
        isBannerDismissed = false
        return true
    }
}
