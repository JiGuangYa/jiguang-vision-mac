import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

public enum UpdateConfiguration {
    public static let feedURL = URL(string: "https://apps.jiguang.fun/updates/vision/update.json")!
    /// Public half of the key kept by `scripts/update-signing.swift`; `publish-update.sh` checks they match.
    public static let publicKey = "Ts7dDfQ8bxFML9SDhPcD5JVEwbVxcBjr9bf09IwzSNs="
    public static let checkInterval: Duration = .seconds(4 * 60 * 60)
}

/// A verified copy of the next build, unpacked and waiting to be swapped in.
public struct StagedUpdate: Sendable, Equatable {
    public let manifest: UpdateManifest
    public let bundleURL: URL
    fileprivate let bundleIdentifier: String

    /// A failed swap can consume the staged copy even though installation failed.
    package var readyAfterInstallFailure: StagedUpdate? {
        FileManager.default.fileExists(atPath: bundleURL.path) ? self : nil
    }
}

public enum UpdateInstaller {
    public enum UpdateError: LocalizedError {
        case invalidSignature
        case invalidArchive
        case targetMissing
        case invalidTarget
        case targetIdentifierMismatch
        case targetAlreadyInstalled
        case targetNewer
        case installFailed(String)

        public var errorDescription: String? {
            switch self {
            case .invalidSignature:
                return "更新包的签名与 JiGuang Vision 的密钥不符，已拒绝安装。"
            case .invalidArchive:
                return "更新包已损坏，或不是更新版本的 JiGuang Vision。"
            case .targetMissing:
                return "找不到要更新的应用，请确认应用仍在原来的位置。"
            case .invalidTarget:
                return "无法读取目标应用的版本信息，已取消安装。"
            case .targetIdentifierMismatch:
                return "原位置的应用标识不符，已取消安装。"
            case .targetAlreadyInstalled:
                return "已安装相同版本，无需更新。"
            case .targetNewer:
                return "已安装更新的版本，无需更新。"
            case .installFailed(let message):
                return "无法替换应用：\(message)"
            }
        }
    }

    public static func isValidSignature(_ signature: String, of data: Data, publicKey: String) -> Bool {
        guard let signatureData = Data(base64Encoded: signature),
              let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else {
            return false
        }
        return key.isValidSignature(signatureData, for: data)
    }

    /// Unpacks `archive` into `directory` once its signature checks out, and accepts the app inside
    /// only if it is a correctly signed, newer build of this app.
    public static func stage(
        archive: URL,
        manifest: UpdateManifest,
        publicKey: String = UpdateConfiguration.publicKey,
        into directory: URL,
        bundleIdentifier: String,
        currentBuild: Int,
        requiredTeamIdentifier: String?
    ) throws -> StagedUpdate {
        try Task.checkCancellation()
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard Int64(data.count) == manifest.length else { throw UpdateError.invalidArchive }
        guard isValidSignature(manifest.signature, of: data, publicKey: publicKey) else {
            throw UpdateError.invalidSignature
        }
        try Task.checkCancellation()

        let fileManager = FileManager.default
        try? fileManager.removeItem(at: directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var accepted = false
        defer { if !accepted { try? fileManager.removeItem(at: directory) } }
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path])
        try Task.checkCancellation()

        let apps = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let bundleURL = apps.first,
              let info = Bundle(url: bundleURL)?.infoDictionary,
              info["CFBundleIdentifier"] as? String == bundleIdentifier,
              let build = (info["CFBundleVersion"] as? String).flatMap(Int.init),
              build == manifest.build, build > currentBuild,
              hasValidCodeSignature(bundleURL, requiredTeamIdentifier: requiredTeamIdentifier) else {
            throw UpdateError.invalidArchive
        }
        try Task.checkCancellation()
        accepted = true
        return StagedUpdate(manifest: manifest, bundleURL: bundleURL, bundleIdentifier: bundleIdentifier)
    }

    /// Whether the app can be replaced without an administrator password. Copies installed from the
    /// .pkg belong to root.
    public static func canReplaceWithoutAuthorization(_ appURL: URL) -> Bool {
        let owner = try? FileManager.default.attributesOfItem(atPath: appURL.path)[.ownerAccountID] as? NSNumber
        guard owner?.uint32Value != 0 else { return false }
        return access(appURL.deletingLastPathComponent().path, W_OK) == 0 && access(appURL.path, W_OK) == 0
    }

    /// An app run from the disk image or translocated by Gatekeeper can't be replaced in place.
    public static func canUpdate(_ appURL: URL) -> Bool {
        guard !appURL.path.contains("/AppTranslocation/") else { return false }
        let values = try? appURL.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        return values?.volumeIsReadOnly != true
    }

    /// The hidden name the new bundle takes next to the app before the swap, and the old one after it.
    public static func swapURL(for appURL: URL) -> URL {
        appURL.deletingLastPathComponent().appendingPathComponent(".\(appURL.lastPathComponent).update")
    }

    private static func validateTarget(_ appURL: URL, for update: StagedUpdate) throws {
        // Bundle may cache the running copy's metadata after an external replacement.
        guard FileManager.default.fileExists(atPath: appURL.path) else { throw UpdateError.targetMissing }
        let plist = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String else {
            throw UpdateError.invalidTarget
        }
        guard identifier == update.bundleIdentifier else { throw UpdateError.targetIdentifierMismatch }
        guard let build = (info["CFBundleVersion"] as? String).flatMap(Int.init), build > 0 else {
            throw UpdateError.invalidTarget
        }
        guard build != update.manifest.build else { throw UpdateError.targetAlreadyInstalled }
        guard build < update.manifest.build else { throw UpdateError.targetNewer }
    }

    /// Swaps the staged bundle in with one atomic rename, so the app is never missing or half-written.
    public static func install(_ update: StagedUpdate, replacing appURL: URL) throws {
        try validateTarget(appURL, for: update)
        let fileManager = FileManager.default
        let swapURL = swapURL(for: appURL)
        try? fileManager.removeItem(at: swapURL)
        do {
            try fileManager.moveItem(at: update.bundleURL, to: swapURL)
        } catch {
            throw UpdateError.installFailed(error.localizedDescription)
        }
        guard renamex_np(swapURL.path, appURL.path, UInt32(RENAME_SWAP)) == 0 else {
            let message = String(cString: strerror(errno))
            try? fileManager.removeItem(at: swapURL)
            throw UpdateError.installFailed(message)
        }
        try? fileManager.removeItem(at: swapURL)
    }

    /// Runs the swap as root after macOS asks for an administrator password. The new bundle keeps the
    /// user as owner, so later updates need no password.
    @MainActor
    public static func installWithAdministratorPrivileges(_ update: StagedUpdate, replacing appURL: URL) throws {
        try validateTarget(appURL, for: update)
        let app = shellQuoted(appURL.path)
        let old = shellQuoted(swapURL(for: appURL).path)
        let new = shellQuoted(update.bundleURL.path)
        let command = "/bin/rm -rf \(old) && /bin/mv \(app) \(old) && "
            + "{ /bin/mv \(new) \(app) || { /bin/mv \(old) \(app); exit 1; }; } && /bin/rm -rf \(old)"
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges") else {
            throw UpdateError.installFailed("无法创建管理员安装脚本。")
        }
        script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            if errorInfo[NSAppleScript.errorNumber] as? Int == Int(userCanceledErr) {
                throw CancellationError()
            }
            throw UpdateError.installFailed(errorInfo[NSAppleScript.errorMessage] as? String ?? "")
        }
    }

    /// Opens the app again once this process has exited.
    public static func relaunch(_ appURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
            "sh", String(getpid()), appURL.path
        ]
        try process.run()
    }

    public static func teamIdentifierMatches(_ teamIdentifier: String?, required: String?) -> Bool {
        required == nil || teamIdentifier == required
    }

    private static func hasValidCodeSignature(_ bundleURL: URL, requiredTeamIdentifier: String?) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &code) == errSecSuccess, let code else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        guard SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else { return false }
        guard requiredTeamIdentifier != nil else { return true }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess else {
            return false
        }
        let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
        return teamIdentifierMatches(team, required: requiredTeamIdentifier)
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try Task.checkCancellation()
        try process.run()
        // A cancelled staging task must stop its own ditto before its
        // directory can be cleaned up, even if the user already retried.
        while ended.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
            guard Task.isCancelled else { continue }
            if process.isRunning {
                process.terminate()
                if ended.wait(timeout: .now() + .milliseconds(400)) == .timedOut, process.isRunning {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                }
            }
            break
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw UpdateError.invalidArchive }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
