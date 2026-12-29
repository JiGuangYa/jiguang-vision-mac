import Darwin
import Foundation

package struct WatchFolderIssue: LocalizedError {
    let message: String
    package var errorDescription: String? { message }
    package init(_ message: String) { self.message = message }
}

/// No path-only fallback after a move, unmount or replacement. The application
/// is not sandboxed. Resolve local bookmarks without prompting or mounting.
package struct WatchFolderConfiguration: Codable, Equatable, Sendable {
    private struct Directory: Codable, Equatable, Sendable {
        let url: URL
        let bookmark: Data
        let volume: String
        let inode: ino_t
        let physicalPath: String

        init(_ selected: URL) throws {
            guard selected.isFileURL, selected.host == nil || selected.host == "" || selected.host == "localhost",
                  (try selected.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true
            else { throw WatchFolderIssue("请选择本机文件夹，不能使用符号链接。") }
            let url = selected.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            let values = try url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeUUIDStringKey, .isUbiquitousItemKey])
            guard values.volumeIsLocal == true, let uuid = values.volumeUUIDString, values.isUbiquitousItem != true
            else { throw WatchFolderIssue("仅支持已挂载的本地磁盘，请选择本机文件夹。") }
            self.url = url
            volume = uuid
            physicalPath = try Self.physical(url)
            inode = try Self.info(physicalPath, name: url.lastPathComponent).st_ino
            bookmark = try url.bookmarkData()
        }

        // Foundation can shorten /private/var to the system alias /var.
        // Resolve only the explicitly authorized root, never its descendants.
        private static func physical(_ url: URL) throws -> String {
            guard let pointer = realpath(url.path, nil) else { throw DurableFileSystem.posixError(errno) }
            defer { free(pointer) }
            guard let path = String(validatingCString: pointer) else { throw CocoaError(.fileReadInvalidFileName) }
            return path
        }

        private static func info(_ path: String, name: String) throws -> stat {
            var info = stat()
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw WatchFolderIssue("无法读取“\(name)”，请重新选择文件夹以授权。") }
            defer { close(fd) }
            guard fstat(fd, &info) == 0 else { throw DurableFileSystem.posixError(errno) }
            return info
        }

        func validate() throws -> dev_t {
            var stale = false
            let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                   relativeTo: nil, bookmarkDataIsStale: &stale)
            let values = try resolved.resourceValues(forKeys: [.volumeIsLocalKey, .volumeUUIDStringKey, .isUbiquitousItemKey])
            guard !stale, url.isFileURL, resolved.isFileURL,
                  try Self.physical(resolved) == physicalPath, try Self.physical(url) == physicalPath,
                  values.volumeIsLocal == true, values.volumeUUIDString == volume, values.isUbiquitousItem != true
            else { throw WatchFolderIssue("文件夹位置或权限已改变，请重新选择目录以授权。") }
            let info = try Self.info(physicalPath, name: url.lastPathComponent)
            guard info.st_ino == inode else { throw WatchFolderIssue("文件夹已被替换，请重新选择目录以授权。") }
            return info.st_dev
        }

        // Path spelling is insufficient on case-insensitive volumes, and
        // /var and /private/var may both name an authorized directory.
        func isWithin(_ other: Directory, on device: dev_t) throws -> Bool {
            guard volume == other.volume else { return false }
            var ancestor = physicalPath
            while !ancestor.isEmpty {
                var info = stat()
                guard lstat(ancestor, &info) == 0 else { throw WatchFolderIssue("无法核实目录位置，请重新授权。") }
                if info.st_dev == device && info.st_ino == other.inode { return true }
                if ancestor == "/" { break }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            return false
        }
    }

    private let version: Int
    private let source: Directory
    private let destination: Directory
    package let preset: ProcessingPreset
    package var enabled: Bool
    package var input: URL { source.url }
    package var output: URL { destination.url }
    fileprivate var sourceVolume: String { source.volume }
    fileprivate var outputVolume: String { destination.volume }
    fileprivate func outputDevice() throws -> dev_t { try destination.validate() }
    func sharesInput(with other: Self) -> Bool {
        source.volume == other.source.volume && source.inode == other.source.inode &&
            preset.mode.expectsImages == other.preset.mode.expectsImages
    }
    func contains(_ url: URL) -> Bool { physicalInputPath(url) != nil }

    fileprivate func allowsDescent(_ url: URL, device: dev_t) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw DurableFileSystem.posixError(errno) }
        guard info.st_dev == device, info.st_mode & S_IFMT == S_IFDIR,
              info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
              source.volume != destination.volume || info.st_ino != destination.inode,
              !WatchFolderScanner.generatedDirectory(url.lastPathComponent) else { return false }
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .isHiddenKey, .isAliasFileKey])
        return values.isUbiquitousItem != true && values.isHidden != true && values.isAliasFile != true
    }
    fileprivate func physicalInputPath(_ file: URL) -> String? {
        let components = file.pathComponents
        let root = input.pathComponents
        guard components.count > root.count, components.starts(with: root),
              !components.contains("..") else { return nil }
        return source.physicalPath + "/" + components.dropFirst(root.count).joined(separator: "/")
    }
    package var options: ProcessingOptions {
        var options = preset.options.withoutPresetExcludedValues
        options.outputDirectory = output
        return options
    }

    package init(input: URL, output: URL, preset: ProcessingPreset, enabled: Bool) throws {
        version = 1
        source = try Directory(input)
        destination = try Directory(output)
        self.preset = preset
        self.enabled = enabled
        _ = try validate()
    }

    func validate() throws -> dev_t {
        guard version == 1, preset.validationIssue == nil else { throw WatchFolderIssue("监视预设或配置已失效，请重新设置。") }
        let device = try source.validate()
        let outputDevice = try destination.validate()
        guard try !source.isWithin(destination, on: outputDevice),
              !MediaFileDiscovery.isInsideExcludedSubtree(input, excludedSubtrees: [output]),
              !input.pathComponents.contains(where: WatchFolderScanner.generatedDirectory)
        else { throw WatchFolderIssue("监视目录不能与输出目录相同、位于输出目录内或使用默认成品目录。可以将输出放在监视目录的子目录中。") }
        guard access(input.path, R_OK | X_OK) == 0, access(output.path, W_OK | X_OK) == 0
        else { throw WatchFolderIssue("需要读取监视目录并写入输出目录，请重新授权。") }
        return device
    }
}

package struct WatchFolderFile: Codable, Hashable, Sendable {
    /// Independent of the path, so renaming an already completed file cannot
    /// feed it back. Replacement at the same name, size and mtime is distinct.
    struct Fingerprint: Codable, Hashable, Sendable {
        let volume: String
        let inode: ino_t
        let birth: Int
        let birthNanos: Int
        let size: Int64
        let modified: Int
        let modifiedNanos: Int
    }

    package let url: URL
    let fingerprint: Fingerprint
    private let changed: Int
    private let changedNanos: Int

    fileprivate init?(_ url: URL, device: dev_t, volume: String) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_dev == device, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0, info.st_size > 0 else { return nil }
        self.url = url
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
        fingerprint = Self.identity(info, volume: volume)
    }

    private static func identity(_ info: stat, volume: String) -> Fingerprint {
        Fingerprint(volume: volume, inode: info.st_ino,
            birth: info.st_birthtimespec.tv_sec, birthNanos: info.st_birthtimespec.tv_nsec,
            size: info.st_size, modified: info.st_mtimespec.tv_sec, modifiedNanos: info.st_mtimespec.tv_nsec)
    }

    // Read only potential candidates, never all previously completed media.
    // Check the opened descriptor as well as lstat so an intervening rename,
    // FIFO or symlink substitution cannot pass the admission check.
    fileprivate func readable(device: dev_t, in configuration: WatchFolderConfiguration) -> Bool {
        guard let path = configuration.physicalInputPath(url) else { return false }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | O_SHLOCK)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        var byte: UInt8 = 0
        return fstat(fd, &info) == 0 && info.st_dev == device && info.st_mode & S_IFMT == S_IFREG
            && info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0
            && info.st_ctimespec.tv_sec == changed && info.st_ctimespec.tv_nsec == changedNanos
            && Self.identity(info, volume: fingerprint.volume) == fingerprint && read(fd, &byte, 1) == 1
    }

    package func stillReady(in configuration: WatchFolderConfiguration) throws -> Bool {
        let device = try configuration.validate()
        guard fingerprint.volume == configuration.sourceVolume, readable(device: device, in: configuration) else { return false }
        // A parent may have been renamed into the output tree or replaced
        // by a hidden directory since the enumeration, including on resume.
        var ancestor = url.deletingLastPathComponent()
        while ancestor.path != configuration.input.path {
            guard ancestor.path != "/", try configuration.allowsDescent(ancestor, device: device) else { return false }
            ancestor.deleteLastPathComponent()
        }
        return true
    }

    static func outputIdentity(_ output: URL, in configuration: WatchFolderConfiguration) -> Fingerprint? {
        guard output.deletingLastPathComponent().standardizedFileURL.path == configuration.output.path,
              let device = try? configuration.outputDevice() else { return nil }
        return Self(output, device: device, volume: configuration.outputVolume)?.fingerprint
    }
}

/// Owned by one background polling task. Start with a new scanner after a
/// directory, preset, enablement or authorization change.
package struct WatchFolderScanner {
    private var observations: [URL: (file: WatchFolderFile, count: Int)] = [:]
    package private(set) var warning: String?
    package init() {}

    fileprivate static func generatedDirectory(_ name: String) -> Bool {
        MediaFileDiscovery.generatedOutputDirectoryNames.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
            || ["jiguang vision preview", "jiguang vision engine preview"].contains(name.lowercased())
    }

    private func temporary(_ url: URL) -> Bool {
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        return name.hasPrefix("~") || name.hasSuffix("~")
            || ["part", "partial", "tmp", "temp", "crdownload", "download", "filepart"].contains {
                name.split(separator: ".").contains(Substring($0)) || name.hasSuffix("-" + $0) || name.hasSuffix("_" + $0)
            }
    }

    package mutating func scan(_ configuration: WatchFolderConfiguration, store: WatchFolderStore) throws -> WatchFolderFile? {
        warning = nil
        guard configuration.enabled else { observations.removeAll(); return nil }
        let device = try configuration.validate()
        var unreadable: URL?
        func note(_ url: URL) { if unreadable == nil { unreadable = url } }
        let found = try MediaFileDiscovery.discover(in: [configuration.input], mode: configuration.preset.mode,
            excludingSubtrees: [configuration.output], descendingInto: { url in
                do { return try configuration.allowsDescent(url, device: device) }
                catch { note(url); return false }
            }, unreadable: note)
        let excluded = try store.exclusions()
        var next: [URL: (file: WatchFolderFile, count: Int)] = [:]
        var candidate: WatchFolderFile?
        for url in found.files {
            try Task.checkCancellation()
            guard !temporary(url), !url.pathComponents.dropLast().contains(where: Self.generatedDirectory),
                  let file = WatchFolderFile(url, device: device, volume: configuration.sourceVolume),
                  !excluded.contains(file.fingerprint) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .isHiddenKey, .isAliasFileKey])
            else { note(url); continue }
            guard values.isUbiquitousItem != true, values.isHidden != true, values.isAliasFile != true else { continue }
            guard file.readable(device: device, in: configuration) else { note(url); continue }
            let previous = observations[url]
            let count = previous?.file == file ? min(3, (previous?.count ?? 0) + 1) : 1
            next[url] = (file, count)
            if count == 3, candidate == nil { candidate = file }
        }
        observations = next
        if let unreadable {
            warning = "暂时无法读取“\(unreadable.lastPathComponent)”，请检查文件占用和读取权限。其他素材会继续检查。"
        }
        // A single admission per poll keeps a waiting file from changing
        // for minutes behind a long video without another stability check.
        guard let candidate, try candidate.stillReady(in: configuration) else { return nil }
        return candidate
    }
}
