import Compression
import Foundation

/// Manages offline video files stored on disk in `Documents/OfflineVideos/`
/// and builds/extracts full `.zip` backups (backup.json + offline media files)
/// using streaming I/O so large videos never spike WebView memory.
final class OfflineMediaManager {
    static let shared = OfflineMediaManager()

    struct StoredMediaInfo {
        let key: String
        let filename: String
        let size: Int64
    }

    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.kenhbexem.offlinemedia")

    let mediaDirectory: URL

    private init() {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        mediaDirectory = docs.appendingPathComponent("OfflineVideos", isDirectory: true)
        ensureDirectory()
    }

    private func ensureDirectory() {
        if !fm.fileExists(atPath: mediaDirectory.path) {
            try? fm.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        }
    }

    func sanitizeKey(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let scalars = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let cleaned = String(scalars)
        return cleaned.isEmpty ? "media_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    func sanitizeExt(_ raw: String) -> String {
        let lower = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let allowed = CharacterSet.alphanumerics
        let scalars = lower.unicodeScalars.filter { allowed.contains($0) }
        let cleaned = String(scalars)
        let supported = ["mp4", "mov", "m4v", "webm", "mkv", "3gp", "avi"]
        if supported.contains(cleaned) { return cleaned }
        return "mp4"
    }

    func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mov": return "video/quicktime"
        case "m4v": return "video/x-m4v"
        case "webm": return "video/webm"
        case "mkv": return "video/x-matroska"
        case "3gp": return "video/3gpp"
        default: return "video/mp4"
        }
    }

    func mediaURL(forKey rawKey: String) -> URL? {
        let safeKey = sanitizeKey(rawKey)
        ensureDirectory()
        let directMP4 = mediaDirectory.appendingPathComponent("\(safeKey).mp4")
        if fm.fileExists(atPath: directMP4.path) { return directMP4 }

        guard let items = try? fm.contentsOfDirectory(
            at: mediaDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        let prefix = safeKey + "."
        return items.first { $0.lastPathComponent.hasPrefix(prefix) || $0.lastPathComponent == safeKey }
    }

    func saveUploadedFile(from tempURL: URL, key rawKey: String, ext rawExt: String) throws -> StoredMediaInfo {
        try ioQueue.sync {
            ensureDirectory()
            let safeKey = sanitizeKey(rawKey)
            let safeExt = sanitizeExt(rawExt)

            // Remove any existing file with the same key under another extension
            if let existing = mediaURL(forKey: safeKey) {
                try? fm.removeItem(at: existing)
            }

            let filename = "\(safeKey).\(safeExt)"
            let destURL = mediaDirectory.appendingPathComponent(filename)
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            try fm.moveItem(at: tempURL, to: destURL)
            let attrs = (try? fm.attributesOfItem(atPath: destURL.path)) ?? [:]
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return StoredMediaInfo(key: safeKey, filename: filename, size: size)
        }
    }

    func deleteMedia(forKey rawKey: String) {
        ioQueue.sync {
            if let url = mediaURL(forKey: rawKey) {
                try? fm.removeItem(at: url)
            }
        }
    }

    func clearAll() {
        ioQueue.sync {
            ensureDirectory()
            if let items = try? fm.contentsOfDirectory(at: mediaDirectory, includingPropertiesForKeys: nil) {
                for item in items {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    func listStoredMedia() -> [StoredMediaInfo] {
        ioQueue.sync {
            ensureDirectory()
            guard let items = try? fm.contentsOfDirectory(
                at: mediaDirectory,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }
            var result: [StoredMediaInfo] = []
            for url in items {
                let filename = url.lastPathComponent
                let key = url.deletingPathExtension().lastPathComponent
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey])
                let size = Int64(vals?.fileSize ?? 0)
                result.append(StoredMediaInfo(key: key, filename: filename, size: size))
            }
            return result
        }
    }

    // MARK: - Full Backup ZIP (STORE method, streaming I/O)

    func createFullBackupZip(filename: String, backupJson: String, mediaKeys: [String]) throws -> URL {
        ensureDirectory()
        let safeName = filename.replacingOccurrences(of: "/", with: "_")
        let zipURL = fm.temporaryDirectory.appendingPathComponent(safeName)
        if fm.fileExists(atPath: zipURL.path) {
            try? fm.removeItem(at: zipURL)
        }

        let writer = try StreamingZipWriter(destinationURL: zipURL)
        try writer.addData(Data(backupJson.utf8), entryName: "backup.json")

        var addedKeys = Set<String>()
        for rawKey in mediaKeys {
            let safeKey = sanitizeKey(rawKey)
            if addedKeys.contains(safeKey) { continue }
            if let fileURL = mediaURL(forKey: safeKey) {
                addedKeys.insert(safeKey)
                try writer.addFile(at: fileURL, entryName: "media/\(fileURL.lastPathComponent)")
            }
        }

        try writer.finish()
        return zipURL
    }

    func restoreFromBackupZip(zipURL: URL) throws -> (backupJson: String, restoredMediaCount: Int) {
        ensureDirectory()
        let reader = try StreamingZipReader(sourceURL: zipURL)
        let entries = try reader.listEntries()

        var backupJsonString: String?
        var restoredCount = 0

        for entry in entries {
            let name = entry.name
            if name.hasSuffix("/") { continue }
            if name == "backup.json" || name.hasSuffix("/backup.json") {
                let data = try reader.extractData(for: entry)
                if let text = String(data: data, encoding: .utf8) {
                    backupJsonString = text
                }
            } else if name.hasPrefix("media/") || name.contains("/media/") {
                let base = (name as NSString).lastPathComponent
                if base.isEmpty || base.hasPrefix(".") { continue }
                let rawKey = (base as NSString).deletingPathExtension
                let rawExt = (base as NSString).pathExtension
                let safeKey = sanitizeKey(rawKey)
                let safeExt = sanitizeExt(rawExt)
                let tempFile = fm.temporaryDirectory.appendingPathComponent("restore_\(UUID().uuidString).\(safeExt)")
                defer { try? fm.removeItem(at: tempFile) }
                try reader.extractFile(entry, to: tempFile)
                _ = try saveUploadedFile(from: tempFile, key: safeKey, ext: safeExt)
                restoredCount += 1
            }
        }

        guard let json = backupJsonString, !json.isEmpty else {
            throw NSError(
                domain: "OfflineMediaManager",
                code: 1001,
                userInfo: [NSLocalizedDescriptionKey: "Tệp .zip không chứa dữ liệu backup.json hợp lệ."]
            )
        }
        return (json, restoredCount)
    }
}

// MARK: - Pure Swift CRC32 + Streaming ZIP32 Writer / Reader

private enum ZipCRC32 {
    static let table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func update(_ crc: UInt32, data: Data) -> UInt32 {
        var c = crc
        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<rawBuf.count {
                let idx = Int((c ^ UInt32(ptr[i])) & 0xFF)
                c = table[idx] ^ (c >> 8)
            }
        }
        return c
    }

    static func compute(_ data: Data) -> UInt32 {
        return update(0xFFFFFFFF, data: data) ^ 0xFFFFFFFF
    }
}

private extension Data {
    mutating func appendLE16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE32(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }

    func readLE16(at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func readLE32(at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}

private final class StreamingZipWriter {
    private struct CentralEntry {
        let nameData: Data
        let crc32: UInt32
        let size: UInt32
        let localHeaderOffset: UInt32
    }

    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var entries: [CentralEntry] = []
    private let chunkSize = 256 * 1024

    init(destinationURL: URL) throws {
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        handle = try FileHandle(forWritingTo: destinationURL)
    }

    deinit {
        try? handle.close()
    }

    private func writeChunk(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
    }

    func addData(_ data: Data, entryName: String) throws {
        let nameData = Data(entryName.utf8)
        let crc = ZipCRC32.compute(data)
        let size = UInt32(data.count)
        let localOffset = UInt32(offset)

        var header = Data()
        header.appendLE32(0x04034B50) // Local file header signature
        header.appendLE16(20)         // Version needed (2.0)
        header.appendLE16(0x0800)     // UTF-8 filename flag
        header.appendLE16(0)          // Compression method: STORE
        header.appendLE16(0)          // Mod time
        header.appendLE16(0)          // Mod date
        header.appendLE32(crc)
        header.appendLE32(size)
        header.appendLE32(size)
        header.appendLE16(UInt16(nameData.count))
        header.appendLE16(0)          // Extra length
        header.append(nameData)

        try writeChunk(header)
        if !data.isEmpty {
            try writeChunk(data)
        }
        entries.append(CentralEntry(nameData: nameData, crc32: crc, size: size, localHeaderOffset: localOffset))
    }

    func addFile(at fileURL: URL, entryName: String) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize64 = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize64 <= UInt64(UInt32.max), offset + fileSize64 < UInt64(UInt32.max) else {
            throw NSError(
                domain: "StreamingZipWriter",
                code: 2001,
                userInfo: [NSLocalizedDescriptionKey: "Tổng dung lượng video offline vượt quá giới hạn 4GB của tệp .zip."]
            )
        }

        // First pass: streaming CRC32 calculation (256 KB buffer, minimal RAM)
        var crc: UInt32 = 0xFFFFFFFF
        do {
            let reader = try FileHandle(forReadingFrom: fileURL)
            defer { try? reader.close() }
            while true {
                let chunk = try reader.read(upToCount: chunkSize) ?? Data()
                if chunk.isEmpty { break }
                crc = ZipCRC32.update(crc, data: chunk)
            }
        }
        crc ^= 0xFFFFFFFF

        let nameData = Data(entryName.utf8)
        let size = UInt32(fileSize64)
        let localOffset = UInt32(offset)

        var header = Data()
        header.appendLE32(0x04034B50)
        header.appendLE16(20)
        header.appendLE16(0x0800)
        header.appendLE16(0) // STORE
        header.appendLE16(0)
        header.appendLE16(0)
        header.appendLE32(crc)
        header.appendLE32(size)
        header.appendLE32(size)
        header.appendLE16(UInt16(nameData.count))
        header.appendLE16(0)
        header.append(nameData)
        try writeChunk(header)

        // Second pass: stream file contents directly into zip
        let reader = try FileHandle(forReadingFrom: fileURL)
        defer { try? reader.close() }
        while true {
            let chunk = try reader.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            try writeChunk(chunk)
        }

        entries.append(CentralEntry(nameData: nameData, crc32: crc, size: size, localHeaderOffset: localOffset))
    }

    func finish() throws {
        let cdOffset = UInt32(offset)
        var cdData = Data()
        for e in entries {
            cdData.appendLE32(0x02014B50) // Central directory header signature
            cdData.appendLE16(20)         // Version made by
            cdData.appendLE16(20)         // Version needed
            cdData.appendLE16(0x0800)     // UTF-8 flag
            cdData.appendLE16(0)          // STORE
            cdData.appendLE16(0)
            cdData.appendLE16(0)
            cdData.appendLE32(e.crc32)
            cdData.appendLE32(e.size)
            cdData.appendLE32(e.size)
            cdData.appendLE16(UInt16(e.nameData.count))
            cdData.appendLE16(0)          // Extra length
            cdData.appendLE16(0)          // Comment length
            cdData.appendLE16(0)          // Disk number
            cdData.appendLE16(0)          // Internal attrs
            cdData.appendLE32(0)          // External attrs
            cdData.appendLE32(e.localHeaderOffset)
            cdData.append(e.nameData)
        }
        try writeChunk(cdData)

        var eocd = Data()
        eocd.appendLE32(0x06054B50)       // End of central directory signature
        eocd.appendLE16(0)                // Disk number
        eocd.appendLE16(0)                // Disk with CD
        eocd.appendLE16(UInt16(entries.count))
        eocd.appendLE16(UInt16(entries.count))
        eocd.appendLE32(UInt32(cdData.count))
        eocd.appendLE32(cdOffset)
        eocd.appendLE16(0)                // Comment length
        try writeChunk(eocd)
        try handle.close()
    }
}

private final class StreamingZipReader {
    struct Entry {
        let name: String
        let compressionMethod: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    private let sourceURL: URL
    private let fileSize: UInt64
    private let chunkSize = 256 * 1024

    init(sourceURL: URL) throws {
        self.sourceURL = sourceURL
        let attrs = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        self.fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize >= 22 else {
            throw NSError(domain: "StreamingZipReader", code: 3001, userInfo: [NSLocalizedDescriptionKey: "Tệp .zip không hợp lệ."])
        }
    }

    func listEntries() throws -> [Entry] {
        let handle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? handle.close() }

        let tailLen = min(fileSize, UInt64(65557))
        let tailStart = fileSize - tailLen
        try handle.seek(toOffset: tailStart)
        let tail = try handle.read(upToCount: Int(tailLen)) ?? Data()

        var eocdPos = -1
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.readLE32(at: i) == 0x06054B50 {
                    eocdPos = i
                    break
                }
            }
        }
        guard eocdPos >= 0 else {
            throw NSError(domain: "StreamingZipReader", code: 3002, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy mục lục tệp .zip."])
        }

        let totalEntries = Int(tail.readLE16(at: eocdPos + 10))
        let cdSize = Int(tail.readLE32(at: eocdPos + 12))
        let cdOffset = UInt64(tail.readLE32(at: eocdPos + 16))

        try handle.seek(toOffset: cdOffset)
        let cdData = try handle.read(upToCount: cdSize) ?? Data()

        var pos = 0
        var entries: [Entry] = []
        for _ in 0..<totalEntries {
            guard pos + 46 <= cdData.count, cdData.readLE32(at: pos) == 0x02014B50 else { break }
            let method = cdData.readLE16(at: pos + 10)
            let compSize = UInt64(cdData.readLE32(at: pos + 20))
            let uncompSize = UInt64(cdData.readLE32(at: pos + 24))
            let nameLen = Int(cdData.readLE16(at: pos + 28))
            let extraLen = Int(cdData.readLE16(at: pos + 30))
            let commentLen = Int(cdData.readLE16(at: pos + 32))
            let localOffset = UInt64(cdData.readLE32(at: pos + 42))

            let nameStart = pos + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= cdData.count else { break }
            let name = String(data: cdData.subdata(in: nameStart..<nameEnd), encoding: .utf8) ?? ""
            entries.append(Entry(
                name: name,
                compressionMethod: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset
            ))
            pos = nameEnd + extraLen + commentLen
        }
        return entries
    }

    private func dataStartOffset(for entry: Entry, handle: FileHandle) throws -> UInt64 {
        try handle.seek(toOffset: entry.localHeaderOffset)
        let localHdr = try handle.read(upToCount: 30) ?? Data()
        guard localHdr.count == 30, localHdr.readLE32(at: 0) == 0x04034B50 else {
            throw NSError(domain: "StreamingZipReader", code: 3003, userInfo: [NSLocalizedDescriptionKey: "Header tệp .zip bị lỗi."])
        }
        let nameLen = UInt64(localHdr.readLE16(at: 26))
        let extraLen = UInt64(localHdr.readLE16(at: 28))
        return entry.localHeaderOffset + 30 + nameLen + extraLen
    }

    func extractData(for entry: Entry) throws -> Data {
        let handle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? handle.close() }
        let start = try dataStartOffset(for: entry, handle: handle)
        try handle.seek(toOffset: start)
        let raw = try handle.read(upToCount: Int(entry.compressedSize)) ?? Data()
        if entry.compressionMethod == 0 {
            return raw
        } else if entry.compressionMethod == 8 {
            return try inflateRaw(raw, expectedSize: Int(entry.uncompressedSize))
        } else {
            throw NSError(domain: "StreamingZipReader", code: 3004, userInfo: [NSLocalizedDescriptionKey: "Phương thức nén ZIP không hỗ trợ."])
        }
    }

    func extractFile(_ entry: Entry, to destURL: URL) throws {
        if entry.compressionMethod == 0 {
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            let start = try dataStartOffset(for: entry, handle: reader)
            try reader.seek(toOffset: start)

            FileManager.default.createFile(atPath: destURL.path, contents: nil)
            let writer = try FileHandle(forWritingTo: destURL)
            defer { try? writer.close() }

            var remaining = entry.compressedSize
            while remaining > 0 {
                let toRead = Int(min(remaining, UInt64(chunkSize)))
                let chunk = try reader.read(upToCount: toRead) ?? Data()
                if chunk.isEmpty { break }
                try writer.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
        } else if entry.compressionMethod == 8 {
            let data = try extractData(for: entry)
            try data.write(to: destURL, options: .atomic)
        } else {
            throw NSError(domain: "StreamingZipReader", code: 3005, userInfo: [NSLocalizedDescriptionKey: "Phương thức nén ZIP không hỗ trợ."])
        }
    }

    private func inflateRaw(_ input: Data, expectedSize: Int) throws -> Data {
        let outCap = max(expectedSize, input.count * 4, 4096)
        var outBuffer = Data(count: outCap)
        let decodedSize = input.withUnsafeBytes { srcPtr -> Int in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return outBuffer.withUnsafeMutableBytes { dstPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstBase, outCap, srcBase, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decodedSize > 0 else {
            throw NSError(domain: "StreamingZipReader", code: 3006, userInfo: [NSLocalizedDescriptionKey: "Không thể giải nén mục trong tệp .zip."])
        }
        outBuffer.count = decodedSize
        return outBuffer
    }
}
