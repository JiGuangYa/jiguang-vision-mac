import CryptoKit
import Darwin
import Foundation
import JiGuangVisionCore

/// One record of a hand-built ZIP. The central and local headers can be made
/// to disagree, and the "made by" host can be anything, so the fixtures can
/// reproduce what `ditto` and Info-ZIP read differently.
private struct ZipFixtureEntry {
    var name: String
    var payload: Data
    var method: UInt16 = 0
    var crc: UInt32
    var compressedSize: UInt32
    var uncompressedSize: UInt32
    var localCompressedSize: UInt32?
    var localUncompressedSize: UInt32?
    var hostOS: UInt8 = 3
    var mode: UInt32 = 0o100644
    var usesDataDescriptor = false

    static func stored(
        _ name: String,
        _ data: Data,
        hostOS: UInt8 = 3,
        mode: UInt32 = 0o100644
    ) -> ZipFixtureEntry {
        ZipFixtureEntry(
            name: name,
            payload: data,
            crc: ZipFixture.crc32(data),
            compressedSize: UInt32(data.count),
            uncompressedSize: UInt32(data.count),
            hostOS: hostOS,
            mode: mode
        )
    }
}

private enum ZipFixture {
    /// Writes `entries` in order. `smuggled[i]` is a local record written just
    /// before entry `i` that the central directory never mentions.
    static func write(
        _ entries: [ZipFixtureEntry],
        smuggled: [Int: ZipFixtureEntry] = [:],
        to url: URL
    ) throws {
        var archive = Data()
        var central = Data()
        for (index, entry) in entries.enumerated() {
            if let hidden = smuggled[index] { appendLocalRecord(hidden, to: &archive) }
            let offset = UInt32(archive.count)
            appendLocalRecord(entry, to: &archive)
            let name = Data(entry.name.utf8)
            central.append(le32(0x0201_4B50))
            central.append(le16(UInt16(entry.hostOS) << 8 | 30))
            central.append(le16(20))
            central.append(le16(entry.usesDataDescriptor ? 8 : 0))
            central.append(le16(entry.method))
            central.append(le16(0))
            central.append(le16(0x21))
            central.append(le32(entry.crc))
            central.append(le32(entry.compressedSize))
            central.append(le32(entry.uncompressedSize))
            central.append(le16(UInt16(name.count)))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le16(0))
            central.append(le32(entry.mode << 16))
            central.append(le32(offset))
            central.append(name)
        }
        let centralOffset = UInt32(archive.count)
        archive.append(central)
        archive.append(le32(0x0605_4B50))
        archive.append(le16(0))
        archive.append(le16(0))
        archive.append(le16(UInt16(entries.count)))
        archive.append(le16(UInt16(entries.count)))
        archive.append(le32(UInt32(central.count)))
        archive.append(le32(centralOffset))
        archive.append(le16(0))
        try archive.write(to: url)
    }

    private static func appendLocalRecord(_ entry: ZipFixtureEntry, to archive: inout Data) {
        let name = Data(entry.name.utf8)
        archive.append(le32(0x0403_4B50))
        archive.append(le16(20))
        archive.append(le16(entry.usesDataDescriptor ? 8 : 0))
        archive.append(le16(entry.method))
        archive.append(le16(0))
        archive.append(le16(0x21))
        archive.append(le32(entry.usesDataDescriptor ? 0 : entry.crc))
        archive.append(le32(entry.usesDataDescriptor ? 0 : entry.localCompressedSize ?? entry.compressedSize))
        archive.append(le32(entry.usesDataDescriptor ? 0 : entry.localUncompressedSize ?? entry.uncompressedSize))
        archive.append(le16(UInt16(name.count)))
        archive.append(le16(0))
        archive.append(name)
        archive.append(entry.payload)
        if entry.usesDataDescriptor {
            archive.append(le32(0x0807_4B50))
            archive.append(le32(entry.crc))
            archive.append(le32(entry.compressedSize))
            archive.append(le32(entry.uncompressedSize))
        }
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
            }
        }
        return ~crc
    }

    private static func le16(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    private static func le32(_ value: UInt32) -> Data {
        Data((0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) })
    }
}

/// A raw DEFLATE stream of zeros built from fixed-Huffman blocks of
/// length-258/distance-1 matches. Each block is closed by an empty stored
/// block, so every block after the first is byte-aligned and identical and
/// the stream can be assembled by repetition.
private enum DeflateBomb {
    private static let matchesPerBlock = 65_536

    static func make(blocks: Int) -> (payload: Data, inflatedBytes: Int64) {
        var payload = block(leadingLiteral: true)
        let repeated = block(leadingLiteral: false)
        for _ in 1..<blocks { payload.append(repeated) }
        var final = BitWriter()
        final.bits(1, count: 1)
        final.bits(1, count: 2)
        final.huffman(0, length: 7)
        payload.append(final.finish())
        return (payload, 1 + Int64(blocks) * Int64(matchesPerBlock) * 258)
    }

    private static func block(leadingLiteral: Bool) -> Data {
        var writer = BitWriter()
        writer.bits(0, count: 1)
        writer.bits(1, count: 2)
        if leadingLiteral { writer.huffman(0x30, length: 8) }
        for _ in 0..<matchesPerBlock {
            writer.huffman(0xC5, length: 8)
            writer.huffman(0, length: 5)
        }
        writer.huffman(0, length: 7)
        writer.bits(0, count: 1)
        writer.bits(0, count: 2)
        var bytes = writer.finish()
        bytes.append(contentsOf: [0x00, 0x00, 0xFF, 0xFF])
        return bytes
    }

    private struct BitWriter {
        private var bytes = Data()
        private var accumulator: UInt8 = 0
        private var used = 0

        mutating func bits(_ value: UInt32, count: Int) {
            for index in 0..<count { push(UInt8((value >> index) & 1)) }
        }

        mutating func huffman(_ code: UInt32, length: Int) {
            for index in stride(from: length - 1, through: 0, by: -1) { push(UInt8((code >> index) & 1)) }
        }

        mutating func finish() -> Data {
            if used > 0 {
                bytes.append(accumulator)
                accumulator = 0
                used = 0
            }
            return bytes
        }

        private mutating func push(_ bit: UInt8) {
            accumulator |= bit << used
            used += 1
            if used == 8 {
                bytes.append(accumulator)
                accumulator = 0
                used = 0
            }
        }
    }
}

extension SelfTest {
    static func runArchiveHardeningTests(into failures: inout [String]) async {
        let manager = FileManager.default
        // Foundation may ignore a test runner's private TMPDIR on macOS.
        let temporary = ProcessInfo.processInfo.environment["TMPDIR"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
        } ?? manager.temporaryDirectory
        let root = temporary
            .appendingPathComponent("jgv-archive-hardening-\(UUID().uuidString)", isDirectory: true)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        await runArchivePreflightTests(root: root, into: &failures)
        await runArchiveExtractionTests(root: root, into: &failures)
        runBundleTreeTests(root: root, into: &failures)
        await runBackupPruningTests(root: root, into: &failures)
    }

    private static func inspectionError(_ archive: URL) -> GenerativeModelInstallError? {
        do {
            _ = try GenerativeModelInstaller.inspectArchiveForTest(at: archive)
            return nil
        } catch let error as GenerativeModelInstallError {
            return error
        } catch {
            return .installationFailed(error.localizedDescription)
        }
    }

    private static func isMalformed(_ error: GenerativeModelInstallError?) -> Bool {
        if case .malformedArchive = error { return true }
        return false
    }

    private static func runArchivePreflightTests(root: URL, into failures: inout [String]) async {
        let manager = FileManager.default
        let fixtures = root.appendingPathComponent("preflight", isDirectory: true)
        try? manager.createDirectory(at: fixtures, withIntermediateDirectories: true)

        // A real `ditto -c -k` package uses data descriptors and directory
        // entries; the raw-record inspection must accept it unchanged.
        let package = fixtures.appendingPathComponent("JiGuang-VOSR-CoreML", isDirectory: true)
        let packageModel = package.appendingPathComponent("models/vosr-coreml/VOSRSD2Encoder.mlmodelc/weights", isDirectory: true)
        try? manager.createDirectory(at: packageModel, withIntermediateDirectories: true)
        try? Data(repeating: 7, count: 300_000).write(to: packageModel.appendingPathComponent("weight.bin"))
        try? Data("notice".utf8).write(to: package.appendingPathComponent("models/vosr-coreml/VOSR-COREML-README.md"))
        let honestArchive = fixtures.appendingPathComponent("honest.zip")
        let dittoStatus = runTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", package.path, honestArchive.path])
        let honestSummary = try? GenerativeModelInstaller.inspectArchiveForTest(at: honestArchive)
        check(
            dittoStatus == 0 && honestSummary?.declaredBytes == 300_006 && honestSummary?.entryCount == 7,
            "模型 ZIP 原生预检接受 ditto 生成的数据描述符包并统计全部条目",
            into: &failures
        )

        // `unzip -Zl` shows a FAT-tagged link as "-rw----", yet ditto creates it.
        let fatLink = fixtures.appendingPathComponent("fat-link.zip")
        try? ZipFixture.write(
            [.stored("top/models/vosr-coreml/link", Data("/etc/hosts".utf8), hostOS: 0, mode: 0o120755)],
            to: fatLink
        )
        check(
            inspectionError(fatLink) == .symbolicLink("top/models/vosr-coreml/link"),
            "模型 ZIP 预检按原始属性拒绝 FAT 主机标记的符号链接",
            into: &failures
        )

        let hiddenLink = fixtures.appendingPathComponent("hidden-link.zip")
        try? ZipFixture.write([.stored("top/.cache", Data("/etc".utf8), mode: 0o120755)], to: hiddenLink)
        check(
            inspectionError(hiddenLink) == .symbolicLink("top/.cache"),
            "模型 ZIP 预检拒绝隐藏符号链接",
            into: &failures
        )

        let fifo = fixtures.appendingPathComponent("fifo.zip")
        try? ZipFixture.write([.stored("top/pipe", Data(), mode: 0o010644)], to: fifo)
        check(
            inspectionError(fifo) == .unsupportedFileType("top/pipe"),
            "模型 ZIP 预检拒绝 FIFO 等特殊文件",
            into: &failures
        )

        // `unzip -Zl` prints VMS protection ("RWD,R,R"), which the old text
        // parser skipped when totalling sizes.
        let vms = fixtures.appendingPathComponent("vms.zip")
        try? ZipFixture.write([
            .stored("top/a.bin", Data(count: 100)),
            .stored("top/vms.bin", Data(count: 1_000), hostOS: 2),
        ], to: vms)
        check(
            (try? GenerativeModelInstaller.inspectArchiveForTest(at: vms))?.declaredBytes == 1_100,
            "模型 ZIP 预检统计 VMS 主机标记条目的声明大小",
            into: &failures
        )
        var vmsOversized = ZipFixtureEntry.stored("top/vms-large.bin", Data(count: 16), hostOS: 2)
        vmsOversized.method = 8
        vmsOversized.uncompressedSize = 1_500_000_000
        vmsOversized.usesDataDescriptor = true
        let vmsLarge = fixtures.appendingPathComponent("vms-large.zip")
        try? ZipFixture.write([vmsOversized], to: vmsLarge)
        check(
            inspectionError(vmsLarge) == .oversizedArchive(1_500_000_000),
            "模型 ZIP 预检把 VMS 条目计入 1 GB 声明上限",
            into: &failures
        )

        // ditto extracts the local header's 2 MB while the central directory
        // (and therefore `unzip -Zl`) claims 10 bytes.
        var lyingSize = ZipFixtureEntry.stored("top/big.bin", Data(count: 2 * 1_024 * 1_024))
        lyingSize.compressedSize = 10
        lyingSize.uncompressedSize = 10
        let lying = fixtures.appendingPathComponent("lying-size.zip")
        try? ZipFixture.write([lyingSize], to: lying)
        check(
            isMalformed(inspectionError(lying)),
            "模型 ZIP 预检拒绝本地文件头与中央目录大小不一致",
            into: &failures
        )

        let smuggledArchive = fixtures.appendingPathComponent("smuggled.zip")
        try? ZipFixture.write(
            [.stored("top/a.bin", Data(count: 10)), .stored("top/b.bin", Data(count: 10))],
            smuggled: [1: .stored("top/.hidden-extra.bin", Data(count: 4_096))],
            to: smuggledArchive
        )
        check(
            isMalformed(inspectionError(smuggledArchive)),
            "模型 ZIP 预检拒绝中央目录未描述的本地条目",
            into: &failures
        )

        let duplicate = fixtures.appendingPathComponent("duplicate.zip")
        try? ZipFixture.write(
            [.stored("top/Weight.bin", Data(count: 10)), .stored("top/weight.bin", Data(count: 10))],
            to: duplicate
        )
        check(
            isMalformed(inspectionError(duplicate)),
            "模型 ZIP 预检拒绝仅大小写不同的重复条目",
            into: &failures
        )

        let traversal = fixtures.appendingPathComponent("traversal.zip")
        try? ZipFixture.write([.stored("top/../../escape.bin", Data(count: 10))], to: traversal)
        check(
            inspectionError(traversal) == .unsafeArchivePath("top/../../escape.bin"),
            "模型 ZIP 原生预检拒绝父目录穿越",
            into: &failures
        )
    }

    private static func runArchiveExtractionTests(root: URL, into failures: inout [String]) async {
        let manager = FileManager.default
        let fixtures = root.appendingPathComponent("extraction", isDirectory: true)
        let extractionParent = fixtures.appendingPathComponent("tmp", isDirectory: true)
        let destination = fixtures.appendingPathComponent("models/vosr-coreml", isDirectory: true)
        try? manager.createDirectory(at: extractionParent, withIntermediateDirectories: true)
        func extractionResidue() -> [String] {
            ((try? manager.contentsOfDirectory(atPath: extractionParent.path)) ?? [])
                .filter { $0.hasPrefix("jgv-vosr-install-") }
        }
        func installError(
            _ archive: URL,
            availableCapacity: (@Sendable (URL) throws -> Int64)? = nil
        ) async -> GenerativeModelInstallError? {
            do {
                _ = try await GenerativeModelInstaller().installForTest(
                    from: archive,
                    destination: destination,
                    extractionParent: extractionParent,
                    availableCapacity: availableCapacity
                )
                return nil
            } catch let error as GenerativeModelInstallError {
                return error
            } catch {
                return .installationFailed(error.localizedDescription)
            }
        }

        // Consistent headers, data descriptor, declared 1000 bytes, and a
        // deflate stream that really inflates to 2 GiB: only measuring what
        // ditto writes can stop it.
        let bomb = DeflateBomb.make(blocks: 128)
        var bombEntry = ZipFixtureEntry(
            name: "JiGuang-VOSR-CoreML/models/vosr-coreml/VOSRSD2Encoder.mlmodelc/weights/weight.bin",
            payload: bomb.payload,
            method: 8,
            crc: 0,
            compressedSize: UInt32(bomb.payload.count),
            uncompressedSize: 1_000
        )
        bombEntry.usesDataDescriptor = true
        let bombArchive = fixtures.appendingPathComponent("bomb.zip")
        try? ZipFixture.write([bombEntry], to: bombArchive)
        let preflightAccepted = (try? GenerativeModelInstaller.inspectArchiveForTest(at: bombArchive))?.declaredBytes == 1_000
        let bombError = await installError(bombArchive)
        var stoppedEarly = false
        if case .oversizedArchive(let written) = bombError {
            stoppedEarly = written < bomb.inflatedBytes / 2
        }
        check(
            bomb.inflatedBytes > 2_000_000_000
                && preflightAccepted
                && stoppedEarly
                && extractionResidue().isEmpty
                && !manager.fileExists(atPath: destination.path),
            "解压配额监视在 ditto 写入超出声明体积时立即终止并清理（2 GiB 解压炸弹）",
            into: &failures
        )

        // Pre-extraction space check: ditto must never start.
        let small = fixtures.appendingPathComponent("small.zip")
        try? ZipFixture.write([.stored("top/models/vosr-coreml/a.bin", Data(count: 1_024))], to: small)
        let spaceError = await installError(small, availableCapacity: { _ in 1_000 })
        var spaceCheckedFirst = false
        if case .insufficientDiskSpace(let required, let available) = spaceError {
            spaceCheckedFirst = available == 1_000 && required > 1_024
        }
        check(
            spaceCheckedFirst && extractionResidue().isEmpty,
            "模型 ZIP 在解压前检查磁盘空间，空间不足时不启动 ditto",
            into: &failures
        )

        let fatLink = fixtures.appendingPathComponent("fat-link.zip")
        try? ZipFixture.write(
            [.stored("JiGuang-VOSR-CoreML/models/vosr-coreml/.link", Data("/etc".utf8), hostOS: 0, mode: 0o120755)],
            to: fatLink
        )
        check(
            await installError(fatLink) == .symbolicLink("JiGuang-VOSR-CoreML/models/vosr-coreml/.link")
                && extractionResidue().isEmpty
                && !manager.fileExists(atPath: destination.path),
            "安装流程在解压前拒绝 FAT 标记的隐藏符号链接",
            into: &failures
        )
    }

    private static func runBundleTreeTests(root: URL, into failures: inout [String]) {
        let manager = FileManager.default
        let fixtures = root.appendingPathComponent("tree", isDirectory: true)

        // validateBundle used `.skipsHiddenFiles`; a hidden link is now found.
        let hiddenLinkBundle = fixtures.appendingPathComponent("hidden-link", isDirectory: true)
        try? manager.createDirectory(at: hiddenLinkBundle, withIntermediateDirectories: true)
        try? manager.createSymbolicLink(atPath: hiddenLinkBundle.appendingPathComponent(".cache").path, withDestinationPath: "/etc")
        var hiddenLinkRejected = false
        do {
            try GenerativeModelInstaller.validateBundle(at: hiddenLinkBundle)
        } catch let error as GenerativeModelInstallError {
            hiddenLinkRejected = error == .symbolicLink(".cache")
        } catch {}
        check(hiddenLinkRejected, "模型目录校验用 lstat 完整遍历并拒绝隐藏符号链接", into: &failures)

        let hiddenDirectoryLink = fixtures.appendingPathComponent("hidden-directory", isDirectory: true)
        try? manager.createDirectory(
            at: hiddenDirectoryLink.appendingPathComponent(".git/objects", isDirectory: true),
            withIntermediateDirectories: true
        )
        try? manager.createSymbolicLink(
            atPath: hiddenDirectoryLink.appendingPathComponent(".git/objects/pack").path,
            withDestinationPath: NSHomeDirectory()
        )
        var nestedLinkRejected = false
        do {
            try GenerativeModelInstaller.validateBundle(at: hiddenDirectoryLink)
        } catch let error as GenerativeModelInstallError {
            nestedLinkRejected = error == .symbolicLink(".git/objects/pack")
        } catch {}
        check(nestedLinkRejected, "模型目录校验进入隐藏目录检查符号链接", into: &failures)

        let fifoBundle = fixtures.appendingPathComponent("fifo", isDirectory: true)
        try? manager.createDirectory(at: fifoBundle, withIntermediateDirectories: true)
        _ = mkfifo(fifoBundle.appendingPathComponent(".pipe").path, 0o644)
        var fifoRejected = false
        do {
            try GenerativeModelInstaller.validateBundle(at: fifoBundle)
        } catch let error as GenerativeModelInstallError {
            fifoRejected = error == .unsupportedFileType(".pipe")
        } catch {}
        check(fifoRejected, "模型目录校验拒绝隐藏 FIFO 等非普通文件", into: &failures)

        // Only the 20 expected files are staged; everything else stays behind.
        let expectedPaths = GenerativeModelInstaller.productionBundleRelativePathsForTest
        let source = fixtures.appendingPathComponent("layout-source", isDirectory: true)
        let destination = fixtures.appendingPathComponent("layout-destination/vosr-coreml", isDirectory: true)
        for path in expectedPaths {
            let file = source.appendingPathComponent(path)
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(path.utf8).write(to: file)
        }
        try? Data("finder".utf8).write(to: source.appendingPathComponent(".DS_Store"))
        try? Data(count: 4_096).write(to: source.appendingPathComponent("extra.bin"))
        try? manager.createDirectory(
            at: source.appendingPathComponent("VOSRSD2Encoder.mlmodelc/.hidden", isDirectory: true),
            withIntermediateDirectories: true
        )
        try? Data(count: 4_096).write(to: source.appendingPathComponent("VOSRSD2Encoder.mlmodelc/.hidden/blob.bin"))
        try? manager.createSymbolicLink(
            atPath: source.appendingPathComponent("VOSRSD2Encoder.mlmodelc/weights/.link").path,
            withDestinationPath: "/etc"
        )
        try? manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let layoutResult = try? GenerativeModelInstaller.installPreparedBundleWithProductionLayoutForTest(
            from: source,
            to: destination
        )
        var installedEntries: [String] = []
        var installedLinkOrHidden = false
        try? DurableFileSystem.walkTree(at: destination) { entry in
            if entry.kind == .regularFile { installedEntries.append(entry.relativePath) }
            if entry.kind == .symbolicLink || entry.relativePath.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                installedLinkOrHidden = true
            }
        }
        let contentsMatch = expectedPaths.allSatisfy {
            (try? Data(contentsOf: destination.appendingPathComponent($0))) == Data($0.utf8)
        }
        check(
            expectedPaths.count == 20
                && layoutResult != nil
                && installedEntries.sorted() == expectedPaths.sorted()
                && contentsMatch
                && !installedLinkOrHidden,
            "模型安装只复制预期的 20 个文件，不复制隐藏文件、多余目录或链接",
            into: &failures
        )

        // A link in place of an expected file is refused, not followed.
        let linkedSource = fixtures.appendingPathComponent("linked-source", isDirectory: true)
        let linkedDestination = fixtures.appendingPathComponent("linked-destination/vosr-coreml", isDirectory: true)
        let outside = fixtures.appendingPathComponent("outside.bin")
        try? Data("outside".utf8).write(to: outside)
        for path in expectedPaths {
            let file = linkedSource.appendingPathComponent(path)
            try? manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if path == "VOSRSD2Encoder.mlmodelc/model.mil" {
                try? manager.createSymbolicLink(atPath: file.path, withDestinationPath: outside.path)
            } else {
                try? Data(path.utf8).write(to: file)
            }
        }
        try? manager.createDirectory(at: linkedDestination.deletingLastPathComponent(), withIntermediateDirectories: true)
        var linkedCopyRejected = false
        do {
            _ = try GenerativeModelInstaller.installPreparedBundleWithProductionLayoutForTest(
                from: linkedSource,
                to: linkedDestination
            )
        } catch let error as GenerativeModelInstallError {
            linkedCopyRejected = error == .symbolicLink("VOSRSD2Encoder.mlmodelc/model.mil")
        } catch {}
        let stagingResidue = ((try? manager.contentsOfDirectory(atPath: linkedDestination.deletingLastPathComponent().path)) ?? [])
            .contains { $0.hasPrefix(".vosr-coreml-stage-") }
        check(
            linkedCopyRejected && !manager.fileExists(atPath: linkedDestination.path) && !stagingResidue,
            "复制预期文件时不跟随替换成符号链接的模型文件",
            into: &failures
        )
    }

    private static func runBackupPruningTests(root: URL, into failures: inout [String]) async {
        do {
            try checkShellBackupSource(in: root, into: &failures)
            try checkShellLinkedBackups(in: root, into: &failures)
        } catch {
            failures.append("Shell 安装源夹具：\(error.localizedDescription)")
        }
        for scenario in LinkedDestinationCase.allCases {
            do {
                let passed = try await installWithLinkedDestination(scenario, in: root)
                check(passed, scenario.rawValue, into: &failures)
            } catch {
                failures.append("\(scenario.rawValue)：\(error.localizedDescription)")
            }
        }
        for scenario in BackupInstallCase.allCases {
            do {
                let passed = try await installFromOldestBackup(scenario, in: root)
                check(passed, "旧备份安装源内容不变且按结果修剪（\(scenario.rawValue)）", into: &failures)
            } catch {
                failures.append("旧备份安装源（\(scenario.rawValue)）：\(error.localizedDescription)")
            }
        }
        let manager = FileManager.default
        let parent = root.appendingPathComponent("backups/models", isDirectory: true)
        let destination = parent.appendingPathComponent("vosr-coreml", isDirectory: true)
        try? manager.createDirectory(at: destination, withIntermediateDirectories: true)
        func makeBackup(_ name: String) -> URL {
            let url = parent.appendingPathComponent(name, isDirectory: true)
            try? manager.createDirectory(at: url, withIntermediateDirectories: true)
            try? Data(name.utf8).write(to: url.appendingPathComponent("payload.bin"))
            return url
        }
        let oldest = makeBackup("vosr-coreml.previous.1700000000-\(UUID().uuidString)")
        let middle = makeBackup("vosr-coreml.previous.1750000000-\(UUID().uuidString)")
        // install-generative-models.sh names backups with local wall time;
        // this one is in 2026, newer than both epoch-named backups.
        let scriptBackup = makeBackup("vosr-coreml.previous.20260101-120000")
        let unrecognized = makeBackup("vosr-coreml.previous.manual-copy")
        let notADirectory = parent.appendingPathComponent("vosr-coreml.previous.1600000000-\(UUID().uuidString)")
        try? Data("file".utf8).write(to: notADirectory)
        let linkTarget = makeBackup("unrelated-target")
        let link = parent.appendingPathComponent("vosr-coreml.previous.1650000000-\(UUID().uuidString)")
        try? manager.createSymbolicLink(at: link, withDestinationURL: linkTarget)

        let exists = { (url: URL) in manager.fileExists(atPath: url.path) }
        do {
            _ = try await GenerativeModelInstaller().install(
                from: root.appendingPathComponent("missing-source.zip"),
                destination: destination,
                progress: { _ in }
            )
            failures.append("模型安装源不存在却返回成功")
        } catch {
            check([oldest, middle, scriptBackup].allSatisfy(exists), "安装源不存在时不清理历史备份", into: &failures)
        }

        // A validated, already installed source is a successful locked pass.
        try? manager.createDirectory(
            at: destination.appendingPathComponent("VOSRSD2Encoder.mlmodelc"), withIntermediateDirectories: true
        )
        let result = try? await GenerativeModelInstaller().installForTest(
            from: destination, destination: destination, extractionParent: root,
            validateFixture: { _ in }
        )
        var linkStatus = stat()
        let linkSurvived = lstat(link.path, &linkStatus) == 0 && linkStatus.st_mode & S_IFMT == S_IFLNK
        check(
            result?.wasAlreadyInstalled == true && !exists(oldest) && !exists(middle) && exists(scriptBackup)
                && exists(unrecognized) && exists(notADirectory) && linkSurvived
                && exists(linkTarget.appendingPathComponent("payload.bin"))
                && exists(destination),
            "持有安装锁时只保留最新一份旧模型备份，不触碰无法识别的名称或链接",
            into: &failures
        )

        // After a committed install the backup it just made is the one kept,
        // even if a clock change gives another backup a later timestamp.
        let justCreated = makeBackup("vosr-coreml.previous.1800000000-\(UUID().uuidString)")
        let futureDated = makeBackup("vosr-coreml.previous.4000000000-\(UUID().uuidString)")
        let removed = GenerativeModelInstaller.pruneSupersededBackupsForTest(in: parent, keeping: justCreated)
        check(
            exists(justCreated) && !exists(futureDated) && !exists(scriptBackup)
                && Set(removed.map(\.lastPathComponent)) == [futureDated.lastPathComponent, scriptBackup.lastPathComponent],
            "安装提交后保留本次新建的备份并清理其余旧备份",
            into: &failures
        )
    }

    private static func makeBackupHistory(in parent: URL) throws -> [URL] {
        try [1_600_000_000, 1_700_000_000, 1_750_000_000].map { timestamp in
            let backup = parent.appendingPathComponent("vosr-coreml.previous.\(timestamp)-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            try Data(backup.lastPathComponent.utf8).write(to: backup.appendingPathComponent("payload"))
            return backup
        }
    }

    private static func backupIntact(_ backup: URL) -> Bool {
        (try? Data(contentsOf: backup.appendingPathComponent("payload"))) == Data(backup.lastPathComponent.utf8)
    }

    private static func writeModelFixture(at bundle: URL) throws {
        for path in GenerativeModelInstaller.productionBundleRelativePathsForTest {
            let file = bundle.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: file)
        }
    }

    private nonisolated static func matchesModelFixture(_ directory: URL) -> Bool {
        GenerativeModelInstaller.productionBundleRelativePathsForTest.allSatisfy {
            (try? Data(contentsOf: directory.appendingPathComponent($0))) == Data($0.utf8)
        }
    }

    private enum LinkedDestinationCase: String, CaseIterable {
        case direct = "正式目录链接到有效旧备份时保留该备份并清理无关备份"
        case chain = "正式目录经另一份备份内的中间链接访问模型时保留整条路径"
        case replace = "原子替换无效正式链接后新目录完整，归档的旧链接仍可访问"
        case lostTarget = "复核时旧链接目标消失，跳过本次备份清理"
    }

    private static func installWithLinkedDestination(_ scenario: LinkedDestinationCase, in root: URL) async throws -> Bool {
        let manager = FileManager.default
        let parent = root.appendingPathComponent(scenario.rawValue, isDirectory: true)
        let history = try makeBackupHistory(in: parent)
        let source = parent.appendingPathComponent("external", isDirectory: true)
        let destination = parent.appendingPathComponent("vosr-coreml", isDirectory: true)
        try writeModelFixture(at: source)
        if scenario == .direct || scenario == .chain { try writeModelFixture(at: history[0]) }
        var link = history[0].lastPathComponent
        if scenario == .chain {
            try manager.createSymbolicLink(at: history[1].appendingPathComponent("bridge"), withDestinationURL: history[0])
            link = history[1].lastPathComponent + "/bridge"
        }
        try manager.createSymbolicLink(atPath: destination.path, withDestinationPath: link)
        let result = try await GenerativeModelInstaller().installForTest(
            from: source, destination: destination, extractionParent: root, availableCapacity: { _ in .max }
        ) { directory in
            guard matchesModelFixture(directory) else { throw GenerativeModelInstallError.checksumMismatch("fixture") }
            if scenario == .lostTarget && directory == destination {
                // The old target disappears between the swap and pruning.
                try FileManager.default.removeItem(at: history[0])
            }
        }
        guard matchesModelFixture(destination), matchesModelFixture(source), backupIntact(history[2]) else { return false }
        if scenario == .replace || scenario == .lostTarget {
            guard !result.wasAlreadyInstalled, let backup = result.backupURL,
                  (try? manager.destinationOfSymbolicLink(atPath: destination.path)) == nil,
                  try manager.destinationOfSymbolicLink(atPath: backup.path) == link else { return false }
            if scenario == .lostTarget { return !manager.fileExists(atPath: backup.path) && backupIntact(history[1]) }
            return backupIntact(history[0]) && !manager.fileExists(atPath: history[1].path)
                && (try? Data(contentsOf: backup.appendingPathComponent("payload"))) == Data(link.utf8)
        }
        return result.wasAlreadyInstalled && result.backupURL == nil
            && (try? manager.destinationOfSymbolicLink(atPath: destination.path)) == link
            && backupIntact(history[0])
            && (scenario == .chain ? backupIntact(history[1]) : !manager.fileExists(atPath: history[1].path))
    }

    private static var shellInstaller: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/install-generative-models.sh")
    }

    private static func checkShellBackupSource(in root: URL, into failures: inout [String]) throws {
        let home = root.appendingPathComponent("shell-home", isDirectory: true)
        let parent = home.appendingPathComponent("Library/Application Support/JiGuang Vision Mac/models", isDirectory: true)
        let backups = try makeBackupHistory(in: parent)
        try FileManager.default.createDirectory(
            at: backups[0].appendingPathComponent("VOSRSD2Encoder.mlmodelc"), withIntermediateDirectories: false
        )
        let (status, message) = try runShellInstaller(shellInstaller, source: backups[0], home: home)
        check(
            status == 1 && message.contains("模型校验失败") && backups.allSatisfy(backupIntact),
            "Shell 安装器在临时 HOME 校验失败时保留最老的安装源及其他备份",
            into: &failures
        )
    }

    private enum ShellLinkCase: String, CaseIterable {
        case target = "Shell 保留正式目录链接经过的旧备份"
        case package = "Shell 保留外层模型包入口经过的旧备份"
        case replace = "Shell 替换正式链接后新目录完整，归档的旧链接仍可访问"
        case dangling = "Shell 归档的旧链接无法解析时跳过本次备份清理"
    }

    private static func checkShellLinkedBackups(in root: URL, into failures: inout [String]) throws {
        let manager = FileManager.default
        // Run the installer with a tiny manifest and keep its optional CLI lookup inside the fixture.
        let project = root.appendingPathComponent("shell-project", isDirectory: true)
        let script = project.appendingPathComponent("scripts/install-generative-models.sh")
        let manifest = project.appendingPathComponent("Resources/VOSR-COREML-MANIFEST.json")
        try manager.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try String(contentsOf: shellInstaller, encoding: .utf8)
            .replacingOccurrences(of: "/Applications/", with: "$HOME/Applications/")
            .write(to: script, atomically: true, encoding: .utf8)
        let artifacts = GenerativeModelInstaller.productionBundleRelativePathsForTest
            .filter { $0.contains(".mlmodelc/") }
            .map { path -> [String: Any] in
                let hash = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
                return ["path": path, "bytes": path.utf8.count, "sha256": hash]
            }
        try JSONSerialization.data(withJSONObject: ["artifacts": artifacts]).write(to: manifest)
        let external = project.appendingPathComponent("external", isDirectory: true)
        try writeModelFixture(at: external)
        for scenario in ShellLinkCase.allCases {
            let home = project.appendingPathComponent(scenario.rawValue, isDirectory: true)
            let parent = home.appendingPathComponent("Library/Application Support/JiGuang Vision Mac/models", isDirectory: true)
            let history = try makeBackupHistory(in: parent)
            let target = parent.appendingPathComponent("vosr-coreml", isDirectory: true)
            let source = home.appendingPathComponent("source", isDirectory: true)
            let entry = scenario == .package ? source.appendingPathComponent("models/vosr-coreml", isDirectory: true) : target
            if scenario == .package {
                try writeModelFixture(at: target)
                try manager.createDirectory(at: entry.deletingLastPathComponent(), withIntermediateDirectories: true)
            } else {
                try writeModelFixture(at: source)
            }
            if scenario == .dangling {
                try manager.createSymbolicLink(at: target, withDestinationURL: home.appendingPathComponent("missing"))
            } else if scenario == .replace {
                try manager.createSymbolicLink(at: target, withDestinationURL: history[0])
            } else {
                let bridge = history[0].appendingPathComponent("bridge")
                try manager.createSymbolicLink(at: bridge, withDestinationURL: external)
                try manager.createSymbolicLink(at: entry, withDestinationURL: bridge)
            }
            let (status, message) = try runShellInstaller(script, source: source, home: home)
            let expectedResult: Bool
            if scenario == .dangling {
                expectedResult = message.contains("旧模型已备份到") && backupIntact(history[1])
            } else if scenario == .replace {
                let entries = try manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                expectedResult = message.contains("旧模型已备份到") && entries.contains {
                    $0.lastPathComponent.hasPrefix("vosr-coreml.previous.")
                        && (try? manager.destinationOfSymbolicLink(atPath: $0.path)) == history[0].path
                        && manager.fileExists(atPath: $0.appendingPathComponent("payload").path)
                }
            } else {
                expectedResult = message.contains("无需替换") && matchesModelFixture(entry)
            }
            check(
                status == 0 && expectedResult && matchesModelFixture(target)
                    && backupIntact(history[0]) && backupIntact(history[2])
                    && (scenario == .dangling || !manager.fileExists(atPath: history[1].path)),
                scenario.rawValue,
                into: &failures
            )
        }
    }

    private static func runShellInstaller(_ script: URL, source: URL, home: URL) throws -> (Int32, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, source.path]
        process.environment = [
            "HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": home.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "JGV_ISOLATED_TOOL_DISCOVERY": "1",
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, message)
    }

    private enum BackupInstallCase: String, CaseIterable, Sendable {
        case replace = "成功替换"
        case invalid = "校验失败"
        case cancel = "取消"
        case alias = "符号链接别名"
        case nested = "备份子目录"
        case aliasInBackup = "别名和真实源分别位于两份备份内"
        case chain = "中间符号链接位于另一份备份内"
        case archive = "指向备份内 ZIP 的别名"
        case first = "首次安装"
        case installed = "已安装"
        case postCheck = "安装后复核失败"
    }

    private static func installFromOldestBackup(_ scenario: BackupInstallCase, in root: URL) async throws -> Bool {
        let manager = FileManager.default
        let parent = root.appendingPathComponent("\(scenario.rawValue)/models", isDirectory: true)
        let destination = parent.appendingPathComponent("vosr-coreml", isDirectory: true)
        let history = try makeBackupHistory(in: parent)
        let bundle = scenario == .nested || scenario == .aliasInBackup
            ? history[0].appendingPathComponent("nested", isDirectory: true) : history[0]
        let paths = GenerativeModelInstaller.productionBundleRelativePathsForTest
        try writeModelFixture(at: bundle)
        let source: URL
        let archive = history[0].appendingPathComponent("source.zip")
        var originalZIP: Data?
        if scenario == .archive {
            try ZipFixture.write(paths.map { .stored($0, Data($0.utf8)) }, to: archive)
            originalZIP = try Data(contentsOf: archive)
            source = parent.appendingPathComponent("alias.zip")
            try manager.createSymbolicLink(at: source, withDestinationURL: archive)
        } else if scenario == .alias || scenario == .aliasInBackup || scenario == .chain {
            let alias = (scenario == .alias ? parent : history[1]).appendingPathComponent("alias", isDirectory: true)
            try manager.createSymbolicLink(at: alias, withDestinationURL: bundle)
            if scenario == .chain {
                source = parent.appendingPathComponent("selected", isDirectory: true)
                try manager.createSymbolicLink(atPath: source.path, withDestinationPath: "\(history[1].lastPathComponent)/alias")
            } else {
                source = alias
            }
        } else {
            source = bundle
        }
        let old = Data("old".utf8)
        if scenario == .installed {
            try manager.copyItem(at: bundle, to: destination)
        } else if scenario != .first {
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try old.write(to: destination.appendingPathComponent("old"))
        }
        let installer = GenerativeModelInstaller()
        let result: GenerativeModelInstallResult?
        do {
            if scenario == .invalid || scenario == .cancel {
                // Real size checks reject these files. Cancel after opening the source.
                _ = try await installer.install(from: source, destination: destination) { _ in
                    if scenario == .cancel { installer.cancel() }
                }
                return false
            }
            result = try await installer.installForTest(
                from: source, destination: destination, extractionParent: root, availableCapacity: { _ in .max }
            ) { directory in
                guard matchesModelFixture(directory), !(scenario == .postCheck && directory == destination) else {
                    throw GenerativeModelInstallError.checksumMismatch("fixture")
                }
            }
        } catch is CancellationError where scenario == .cancel {
            result = nil
        } catch GenerativeModelInstallError.incompleteBundle where scenario == .invalid {
            result = nil
        } catch GenerativeModelInstallError.installationFailed(let detail)
            where scenario == .postCheck && detail.contains("安装后复核失败") {
            result = nil
        }
        if let originalZIP {
            guard try Data(contentsOf: source) == originalZIP else { return false }
        } else if !matchesModelFixture(source) {
            return false
        }
        guard matchesModelFixture(bundle), backupIntact(history[0]) else { return false }
        let remaining = try manager.contentsOfDirectory(atPath: parent.path).filter { $0.hasPrefix("vosr-coreml.previous.") }
        guard let result else {
            return remaining.count == 3 && history.allSatisfy(backupIntact)
                && (try? Data(contentsOf: destination.appendingPathComponent("old"))) == old
        }
        guard scenario != .postCheck, matchesModelFixture(destination),
              result.wasAlreadyInstalled == (scenario == .installed) else { return false }
        if scenario == .first || scenario == .installed {
            return result.backupURL == nil && remaining.count == 2 && backupIntact(history[2])
        }
        guard let backup = result.backupURL, (try? Data(contentsOf: backup.appendingPathComponent("old"))) == old else {
            return false
        }
        if scenario == .aliasInBackup || scenario == .chain {
            return remaining.count == 3 && backupIntact(history[1])
        }
        return remaining.count == 2
    }

    private static func runTool(_ executable: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
