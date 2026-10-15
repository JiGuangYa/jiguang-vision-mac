import Darwin
import Foundation

/// Reads a model ZIP's raw records before anything is extracted.
///
/// `ditto` extracts by walking local file headers and applies the Unix mode
/// stored in the external attributes whatever host the entry claims to come
/// from, while Info-ZIP listings come from the central directory and format
/// those attributes per host. This inspector reads the records itself so that:
/// - every entry's declared size counts toward the limit, whatever its host;
/// - a symbolic-link or device mode is rejected even when tagged FAT or VMS;
/// - every local header must agree with its central record, and the local
///   records must tile the archive with no gaps, so a streaming extractor
///   cannot find an entry that the central directory does not describe.
///
/// Declared sizes remain claims: a deflate stream can expand far past them.
/// `GenerativeModelInstaller` enforces the real limit while extracting.
enum ModelArchiveInspector {
    struct Summary: Sendable, Equatable {
        let entryCount: Int
        let declaredBytes: Int64
    }

    struct Limits: Sendable {
        let maximumEntries: Int
        let maximumDeclaredBytes: Int64
        let maximumCentralDirectoryBytes: Int
    }

    private struct CentralEntry {
        let nameBytes: [UInt8]
        let name: String
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let compressedSize: Int64
        let uncompressedSize: Int64
        let localOffset: Int64
        let usesZip64Sizes: Bool
    }

    private static let endOfCentralDirectorySignature: UInt32 = 0x0605_4B50
    private static let zip64EndOfCentralDirectorySignature: UInt32 = 0x0606_4B50
    private static let zip64LocatorSignature: UInt32 = 0x0706_4B50
    private static let centralHeaderSignature: UInt32 = 0x0201_4B50
    private static let localHeaderSignature: UInt32 = 0x0403_4B50
    private static let dataDescriptorSignature: UInt32 = 0x0807_4B50

    private static let encryptedFlag: UInt16 = 1 << 0
    private static let dataDescriptorFlag: UInt16 = 1 << 3
    private static let strongEncryptionFlag: UInt16 = 1 << 6
    private static let maskedHeaderFlag: UInt16 = 1 << 13

    static func inspect(archiveAt url: URL, limits: Limits) throws -> Summary {
        let file = try ArchiveFile(url: url)
        defer { file.close() }

        let directory = try locateCentralDirectory(in: file, limits: limits)
        let entries = try readCentralEntries(
            file: file,
            offset: directory.offset,
            size: directory.size,
            count: directory.count
        )

        var declaredBytes: Int64 = 0
        var seenNames = Set<String>()
        for entry in entries {
            // APFS and HFS+ are case-insensitive by default, so names that
            // differ only by case would overwrite each other on extraction.
            guard seenNames.insert(entry.name.lowercased()).inserted else {
                throw malformed("重复条目 \(entry.name)")
            }
            let (sum, overflow) = declaredBytes.addingReportingOverflow(entry.uncompressedSize)
            declaredBytes = overflow ? Int64.max : sum
        }
        guard declaredBytes > 0, declaredBytes <= limits.maximumDeclaredBytes else {
            throw GenerativeModelInstallError.oversizedArchive(declaredBytes)
        }

        try verifyLocalRecords(entries, file: file, centralDirectoryOffset: directory.offset)
        return Summary(entryCount: entries.count, declaredBytes: declaredBytes)
    }

    // MARK: Central directory

    private static func locateCentralDirectory(
        in file: ArchiveFile,
        limits: Limits
    ) throws -> (offset: Int64, size: Int64, count: Int) {
        let minimumRecord = 22
        guard file.size >= Int64(minimumRecord) else { throw malformed("文件过小") }
        let tailLength = Int(min(file.size, Int64(minimumRecord + Int(UInt16.max))))
        let tailStart = file.size - Int64(tailLength)
        let tail = try file.read(at: tailStart, count: tailLength)

        var recordIndex: Int?
        var index = tail.count - minimumRecord
        while index >= 0 {
            if tail.uint32(at: index) == endOfCentralDirectorySignature,
               Int(tail.uint16(at: index + 20)) == tail.count - index - minimumRecord {
                recordIndex = index
                break
            }
            index -= 1
        }
        guard let recordIndex else { throw malformed("找不到中央目录结尾") }
        let recordOffset = tailStart + Int64(recordIndex)

        let disk = tail.uint16(at: recordIndex + 4)
        let directoryDisk = tail.uint16(at: recordIndex + 6)
        let entriesOnDisk = tail.uint16(at: recordIndex + 8)
        let totalEntries = tail.uint16(at: recordIndex + 10)
        let directorySize = tail.uint32(at: recordIndex + 12)
        let directoryOffset = tail.uint32(at: recordIndex + 16)

        var count = Int64(totalEntries)
        var size = Int64(directorySize)
        var offset = Int64(directoryOffset)
        var directoryEnd = recordOffset

        let needsZip64 = disk == .max || directoryDisk == .max || entriesOnDisk == .max
            || totalEntries == .max || directorySize == .max || directoryOffset == .max
        if needsZip64 {
            let locatorOffset = recordOffset - 20
            guard locatorOffset >= 0 else { throw malformed("缺少 ZIP64 定位记录") }
            let locator = try file.read(at: locatorOffset, count: 20)
            guard locator.uint32(at: 0) == zip64LocatorSignature,
                  locator.uint32(at: 4) == 0,
                  locator.uint32(at: 16) == 1 else {
                throw malformed("ZIP64 定位记录无效或为分卷")
            }
            let zip64Offset = try checkedOffset(locator.uint64(at: 8))
            let header = try file.read(at: zip64Offset, count: 56)
            guard header.uint32(at: 0) == zip64EndOfCentralDirectorySignature else {
                throw malformed("ZIP64 中央目录结尾无效")
            }
            // The record length excludes its leading 12 bytes and must end
            // exactly where the locator begins.
            let recordLength = try checkedOffset(header.uint64(at: 4))
            guard zip64Offset + 12 + recordLength == locatorOffset,
                  header.uint32(at: 16) == 0,
                  header.uint32(at: 20) == 0,
                  header.uint64(at: 24) == header.uint64(at: 32) else {
                throw malformed("ZIP64 中央目录结尾与定位记录不一致或为分卷")
            }
            count = try checkedOffset(header.uint64(at: 32))
            size = try checkedOffset(header.uint64(at: 40))
            offset = try checkedOffset(header.uint64(at: 48))
            directoryEnd = zip64Offset
        } else {
            guard disk == 0, directoryDisk == 0, entriesOnDisk == totalEntries else {
                throw malformed("不支持分卷 ZIP")
            }
        }

        guard count <= Int64(limits.maximumEntries) else {
            throw GenerativeModelInstallError.archiveListingTooLarge
        }
        guard size <= Int64(limits.maximumCentralDirectoryBytes) else {
            throw GenerativeModelInstallError.archiveListingTooLarge
        }
        guard count > 0 else { throw malformed("压缩包为空") }
        guard offset >= 0, offset + size == directoryEnd else {
            throw malformed("中央目录位置与结尾记录不一致")
        }
        return (offset, size, Int(count))
    }

    private static func readCentralEntries(
        file: ArchiveFile,
        offset: Int64,
        size: Int64,
        count: Int
    ) throws -> [CentralEntry] {
        let bytes = try file.read(at: offset, count: Int(size))
        var entries: [CentralEntry] = []
        entries.reserveCapacity(count)
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= bytes.count,
                  bytes.uint32(at: cursor) == centralHeaderSignature else {
                throw malformed("中央目录记录损坏")
            }
            let flags = bytes.uint16(at: cursor + 8)
            let method = bytes.uint16(at: cursor + 10)
            let crc = bytes.uint32(at: cursor + 16)
            let compressed32 = bytes.uint32(at: cursor + 20)
            let uncompressed32 = bytes.uint32(at: cursor + 24)
            let nameLength = Int(bytes.uint16(at: cursor + 28))
            let extraLength = Int(bytes.uint16(at: cursor + 30))
            let commentLength = Int(bytes.uint16(at: cursor + 32))
            let diskStart = bytes.uint16(at: cursor + 34)
            let externalAttributes = bytes.uint32(at: cursor + 38)
            let localOffset32 = bytes.uint32(at: cursor + 42)
            let nameStart = cursor + 46
            let extraStart = nameStart + nameLength
            let recordEnd = extraStart + extraLength + commentLength
            guard recordEnd <= bytes.count else { throw malformed("中央目录记录越界") }
            let nameBytes = Array(bytes[nameStart..<extraStart])
            let extra = Array(bytes[extraStart..<(extraStart + extraLength)])
            cursor = recordEnd

            let name = try validatedName(nameBytes)

            guard flags & (encryptedFlag | strongEncryptionFlag | maskedHeaderFlag) == 0 else {
                throw malformed("\(name) 已加密")
            }
            guard method == 0 || method == 8 else {
                throw malformed("\(name) 使用不支持的压缩方式 \(method)")
            }

            let zip64 = try zip64Fields(
                in: extra,
                uncompressed: uncompressed32 == .max,
                compressed: compressed32 == .max,
                offset: localOffset32 == .max,
                disk: diskStart == .max
            )
            let uncompressedSize = zip64.uncompressed ?? Int64(uncompressed32)
            let compressedSize = zip64.compressed ?? Int64(compressed32)
            let localOffset = zip64.offset ?? Int64(localOffset32)
            guard (zip64.disk ?? Int64(diskStart)) == 0 else { throw malformed("不支持分卷 ZIP") }
            guard method != 0 || compressedSize == uncompressedSize else {
                throw malformed("\(name) 存储大小与原始大小不一致")
            }

            // `ditto` applies the upper 16 bits as a Unix mode even for entries
            // labelled FAT, NTFS, or VMS, so the "made by" host is ignored and
            // only the raw type bits matter.
            let fileType = mode_t(externalAttributes >> 16) & S_IFMT
            if fileType == S_IFLNK {
                throw GenerativeModelInstallError.symbolicLink(name)
            }
            guard fileType == 0 || fileType == S_IFREG || fileType == S_IFDIR else {
                throw GenerativeModelInstallError.unsupportedFileType(name)
            }

            entries.append(CentralEntry(
                nameBytes: nameBytes,
                name: name,
                flags: flags,
                method: method,
                crc: crc,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localOffset: localOffset,
                usesZip64Sizes: zip64.uncompressed != nil || zip64.compressed != nil
            ))
        }
        guard cursor == bytes.count else { throw malformed("中央目录含有未声明的数据") }
        return entries
    }

    private static func validatedName(_ bytes: [UInt8]) throws -> String {
        guard !bytes.isEmpty else { throw malformed("条目名称为空") }
        guard let name = String(bytes: bytes, encoding: .utf8) else {
            throw malformed("条目名称不是 UTF-8")
        }
        if bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) {
            throw GenerativeModelInstallError.unsafeArchivePath(name)
        }
        if let unsafe = GenerativeModelInstaller.firstUnsafeArchivePath(in: name) {
            throw GenerativeModelInstallError.unsafeArchivePath(unsafe)
        }
        return name
    }

    private struct Zip64Values {
        var uncompressed: Int64?
        var compressed: Int64?
        var offset: Int64?
        var disk: Int64?
    }

    /// Reads the ZIP64 extended-information extra field (0x0001). Values are
    /// present only for the header fields that are saturated, in this order.
    private static func zip64Fields(
        in extra: [UInt8],
        uncompressed: Bool,
        compressed: Bool,
        offset: Bool,
        disk: Bool
    ) throws -> Zip64Values {
        var values = Zip64Values()
        guard uncompressed || compressed || offset || disk else { return values }
        var cursor = 0
        while cursor + 4 <= extra.count {
            let identifier = extra.uint16(at: cursor)
            let length = Int(extra.uint16(at: cursor + 2))
            let body = cursor + 4
            guard body + length <= extra.count else { break }
            if identifier == 0x0001 {
                var field = body
                func next(_ width: Int) throws -> Int64 {
                    guard field + width <= body + length else { throw malformed("ZIP64 扩展字段过短") }
                    defer { field += width }
                    if width == 8 { return try checkedOffset(extra.uint64(at: field)) }
                    return Int64(extra.uint32(at: field))
                }
                if uncompressed { values.uncompressed = try next(8) }
                if compressed { values.compressed = try next(8) }
                if offset { values.offset = try next(8) }
                if disk { values.disk = try next(4) }
                return values
            }
            cursor = body + length
        }
        throw malformed("缺少 ZIP64 扩展字段")
    }

    // MARK: Local records

    private static func verifyLocalRecords(
        _ entries: [CentralEntry],
        file: ArchiveFile,
        centralDirectoryOffset: Int64
    ) throws {
        var expectedOffset: Int64 = 0
        for entry in entries.sorted(by: { $0.localOffset < $1.localOffset }) {
            guard entry.localOffset == expectedOffset else {
                throw malformed("\(entry.name) 之前存在未被中央目录描述的数据")
            }
            let header = try file.read(at: entry.localOffset, count: 30)
            guard header.uint32(at: 0) == localHeaderSignature else {
                throw malformed("\(entry.name) 的本地文件头无效")
            }
            let flags = header.uint16(at: 6)
            let method = header.uint16(at: 8)
            let crc = header.uint32(at: 14)
            let compressed32 = header.uint32(at: 18)
            let uncompressed32 = header.uint32(at: 22)
            let nameLength = Int(header.uint16(at: 26))
            let extraLength = Int(header.uint16(at: 28))
            let nameAndExtra = try file.read(
                at: entry.localOffset + 30,
                count: nameLength + extraLength
            )
            guard Array(nameAndExtra[0..<nameLength]) == entry.nameBytes,
                  method == entry.method,
                  flags & (dataDescriptorFlag | encryptedFlag) == entry.flags & (dataDescriptorFlag | encryptedFlag) else {
                throw malformed("\(entry.name) 的本地文件头与中央目录不一致")
            }

            let dataStart = entry.localOffset + 30 + Int64(nameLength + extraLength)
            let dataEnd = dataStart + entry.compressedSize
            guard dataEnd <= centralDirectoryOffset else {
                throw malformed("\(entry.name) 的数据越过中央目录")
            }

            if flags & dataDescriptorFlag == 0 {
                let localExtra = Array(nameAndExtra[nameLength...])
                let zip64 = try zip64Fields(
                    in: localExtra,
                    uncompressed: uncompressed32 == .max,
                    compressed: compressed32 == .max,
                    offset: false,
                    disk: false
                )
                guard crc == entry.crc,
                      (zip64.compressed ?? Int64(compressed32)) == entry.compressedSize,
                      (zip64.uncompressed ?? Int64(uncompressed32)) == entry.uncompressedSize else {
                    throw malformed("\(entry.name) 的本地大小或校验值与中央目录不一致")
                }
                expectedOffset = dataEnd
            } else {
                expectedOffset = try verifyDataDescriptor(for: entry, at: dataEnd, file: file)
            }
        }
        guard expectedOffset == centralDirectoryOffset else {
            throw malformed("最后一个条目与中央目录之间存在未声明的数据")
        }
    }

    /// Returns the offset just past the descriptor after checking that its
    /// values match the central record.
    private static func verifyDataDescriptor(
        for entry: CentralEntry,
        at offset: Int64,
        file: ArchiveFile
    ) throws -> Int64 {
        let width = entry.usesZip64Sizes ? 8 : 4
        let unsignedLength = 4 + 2 * width
        let available = Int(min(Int64(unsignedLength + 4), file.size - offset))
        guard available >= unsignedLength else { throw malformed("\(entry.name) 缺少数据描述符") }
        let bytes = try file.read(at: offset, count: available)
        let signed = available >= unsignedLength + 4 && bytes.uint32(at: 0) == dataDescriptorSignature
        let base = signed ? 4 : 0
        let compressed: Int64
        let uncompressed: Int64
        if width == 8 {
            compressed = try checkedOffset(bytes.uint64(at: base + 4))
            uncompressed = try checkedOffset(bytes.uint64(at: base + 12))
        } else {
            compressed = Int64(bytes.uint32(at: base + 4))
            uncompressed = Int64(bytes.uint32(at: base + 8))
        }
        guard bytes.uint32(at: base) == entry.crc,
              compressed == entry.compressedSize,
              uncompressed == entry.uncompressedSize else {
            throw malformed("\(entry.name) 的数据描述符与中央目录不一致")
        }
        return offset + Int64(base + unsignedLength)
    }

    // MARK: Helpers

    private static func malformed(_ detail: String) -> GenerativeModelInstallError {
        .malformedArchive(detail)
    }

    private static func checkedOffset(_ value: UInt64) throws -> Int64 {
        guard value <= UInt64(Int64.max) else { throw malformed("数值越界") }
        return Int64(value)
    }

    private final class ArchiveFile {
        let size: Int64
        private var descriptor: Int32

        init(url: URL) throws {
            descriptor = try DurableFileSystem.openDescriptor(url.path, O_RDONLY | O_CLOEXEC)
            var status = stat()
            guard Darwin.fstat(descriptor, &status) == 0 else {
                let code = errno
                _ = Darwin.close(descriptor)
                throw DurableFileSystem.posixError(code)
            }
            size = Int64(status.st_size)
        }

        func close() {
            guard descriptor >= 0 else { return }
            _ = Darwin.close(descriptor)
            descriptor = -1
        }

        func read(at offset: Int64, count: Int) throws -> [UInt8] {
            guard offset >= 0, count >= 0, offset <= size, Int64(count) <= size - offset else {
                throw GenerativeModelInstallError.malformedArchive("记录越过文件末尾")
            }
            var buffer = [UInt8](repeating: 0, count: count)
            var filled = 0
            while filled < count {
                let result = buffer.withUnsafeMutableBytes { raw in
                    Darwin.pread(descriptor, raw.baseAddress! + filled, count - filled, off_t(offset) + off_t(filled))
                }
                if result < 0 {
                    if errno == EINTR { continue }
                    throw DurableFileSystem.posixError(errno)
                }
                guard result > 0 else {
                    throw GenerativeModelInstallError.malformedArchive("记录越过文件末尾")
                }
                filled += result
            }
            return buffer
        }
    }
}

private extension Array where Element == UInt8 {
    func uint16(at index: Int) -> UInt16 {
        UInt16(self[index]) | UInt16(self[index + 1]) << 8
    }

    func uint32(at index: Int) -> UInt32 {
        UInt32(uint16(at: index)) | UInt32(uint16(at: index + 2)) << 16
    }

    func uint64(at index: Int) -> UInt64 {
        UInt64(uint32(at: index)) | UInt64(uint32(at: index + 4)) << 32
    }
}
