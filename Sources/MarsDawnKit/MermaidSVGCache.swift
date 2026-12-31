import CryptoKit
import Foundation

/// Inputs that determine a rendered Mermaid SVG.
///
/// Any change to these values can change the SVG Mermaid produces, so all of them are
/// length-prefixed into the key's SHA-256 digest.
public struct MermaidSVGCacheKey: Sendable, Hashable {
    public let source: String
    public let themeID: String
    public let isDark: Bool
    /// Fingerprint of a custom theme's colours, since a user theme can change under the same id.
    public let themeRevision: String
    public let fontFamily: String
    public let fontSize: String
    public let mermaidVersion: String

    public init(
        source: String,
        themeID: String,
        isDark: Bool,
        themeRevision: String = "",
        fontFamily: String,
        fontSize: String = "14px",
        mermaidVersion: String = MermaidSVGCache.bundledMermaidVersion
    ) {
        self.source = source
        self.themeID = themeID
        self.isDark = isDark
        self.themeRevision = themeRevision
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.mermaidVersion = mermaidVersion
    }

    /// SHA-256 hex digest of an unambiguous length-prefixed encoding of every field.
    var digest: String {
        var hasher = SHA256()
        hashLengthPrefixed(source, into: &hasher)
        hashLengthPrefixed(themeID, into: &hasher)
        hasher.update(data: Data([isDark ? 1 : 0]))
        hashLengthPrefixed(themeRevision, into: &hasher)
        hashLengthPrefixed(fontFamily, into: &hasher)
        hashLengthPrefixed(fontSize, into: &hasher)
        hashLengthPrefixed(mermaidVersion, into: &hasher)
        return hexString(hasher.finalize())
    }
}

/// On-disk cache of rendered Mermaid SVGs, keyed by source and rendering configuration.
///
/// Each entry is stored atomically at `<digest>.mdsvg` with a `mdsvg1` magic line and a SHA-256
/// checksum over `key.digest + "\n" + body`. The checksum only detects corruption (whoever can
/// write the cache folder can recompute it); `MermaidSVGGate` is the security check and runs on
/// both store and read. Any invalid or corrupted entry is deleted and treated as a miss.
public actor MermaidSVGCache {
    public nonisolated static let bundledMermaidVersion = "12.0.0"
    public nonisolated static let defaultByteLimit = 32 * 1024 * 1024
    public nonisolated static let defaultEntryByteLimit = 2 * 1024 * 1024

    public nonisolated static var defaultDirectory: URL {
        URL.cachesDirectory
            .appendingPathComponent("MarsDawnKit", isDirectory: true)
            .appendingPathComponent("MermaidSVG", isDirectory: true)
    }

    static let fileExtension = "mdsvg"
    private static let magicLine = Data("mdsvg1\n".utf8)
    private static let checksumHexLength = 64
    /// `mdsvg1\n` (7) + 64-byte SHA-256 hex + `\n` (1).
    nonisolated static let headerByteCount = magicLine.count + checksumHexLength + 1

    private let directory: URL
    private let byteLimit: Int
    private let entryByteLimit: Int

    public init(
        directory: URL = MermaidSVGCache.defaultDirectory,
        byteLimit: Int = MermaidSVGCache.defaultByteLimit,
        entryByteLimit: Int = MermaidSVGCache.defaultEntryByteLimit
    ) {
        self.directory = directory
        self.byteLimit = max(0, byteLimit)
        self.entryByteLimit = max(0, entryByteLimit)
    }

    /// Returns the cached SVG for `key`, or `nil` on a miss or any validation failure.
    ///
    /// Validation runs in order: regular file only, bounded size before reading, magic line,
    /// checksum (corruption check only), strict UTF-8, and `MermaidSVGGate` (the security check).
    /// Any failure deletes the entry; a hit updates its modification date for LRU eviction.
    public func svg(for key: MermaidSVGCacheKey) -> String? {
        let digest = key.digest
        let url = entryURL(forDigest: digest)

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }

        // 1. Regular file only (never follow symlinks or read directories).
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            removeEntry(at: url)
            return nil
        }

        // 2. Size bound checked before reading bytes from disk.
        let maxFileSize = Int64(entryByteLimit) + Int64(Self.headerByteCount)
        guard let fileSize = (attributes[.size] as? NSNumber)?.int64Value,
              fileSize >= 0,
              fileSize <= maxFileSize
        else {
            removeEntry(at: url)
            return nil
        }

        guard let data = try? Data(contentsOf: url),
              Int64(data.count) <= maxFileSize,
              let svg = Self.decodeAndValidate(data: data, keyDigest: digest)
        else {
            removeEntry(at: url)
            return nil
        }

        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return svg
    }

    /// Runs steps 3–6 of the read path: magic, checksum (corruption check only), strict UTF-8,
    /// and `MermaidSVGGate` (the security check).
    private static func decodeAndValidate(data: Data, keyDigest: String) -> String? {
        // 3. Magic line and header framing.
        guard data.count >= headerByteCount,
              data.prefix(magicLine.count) == magicLine,
              data[data.startIndex + headerByteCount - 1] == UInt8(ascii: "\n")
        else { return nil }

        // 4. Integrity checksum (detects corruption; does not establish trust).
        let checksumStart = data.startIndex + magicLine.count
        let storedChecksum = data[checksumStart..<(checksumStart + checksumHexLength)]
        let body = Data(data.dropFirst(headerByteCount))
        let expectedChecksum = checksum(keyDigest: keyDigest, body: body)
        guard storedChecksum.elementsEqual(expectedChecksum.utf8) else { return nil }

        // 5. Strict UTF-8 decoding (no lossy replacement).
        guard let svg = String(data: body, encoding: .utf8) else { return nil }

        // 6. Security gate before the SVG can ever reach innerHTML.
        guard MermaidSVGGate.accepts(svg) else { return nil }
        return svg
    }

    /// Validates and stores `svg` for `key`. Returns `false` if the gate rejects it, it exceeds
    /// the entry or total cache limit, or writing fails; never throws into the caller's render.
    @discardableResult
    public func store(_ svg: String, for key: MermaidSVGCacheKey) -> Bool {
        guard MermaidSVGGate.accepts(svg) else { return false }

        let body = Data(svg.utf8)
        let totalSize = Self.headerByteCount + body.count
        guard body.count <= entryByteLimit, totalSize <= byteLimit else { return false }

        let digest = key.digest
        let checksum = Self.checksum(keyDigest: digest, body: body)

        var payload = Data()
        payload.reserveCapacity(totalSize)
        payload.append(Self.magicLine)
        payload.append(contentsOf: checksum.utf8)
        payload.append(UInt8(ascii: "\n"))
        payload.append(body)

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try payload.write(to: entryURL(forDigest: digest), options: .atomic)
        } catch {
            return false
        }

        evictIfNeeded()
        return true
    }

    /// Removes `url` if present, ignoring missing-file races while rethrowing other errors.
    static func removeItemIfPresent(at url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
    }

    /// Removes all `*.mdsvg` cache files in the cache directory, leaving unrelated files untouched.
    public func removeAll() throws {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
        for url in urls where url.pathExtension == Self.fileExtension {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular
            else { continue }
            try Self.removeItemIfPresent(at: url)
        }
    }

    /// Total on-disk size in bytes of all `*.mdsvg` entries currently in the cache directory.
    public func totalBytes() -> Int {
        entriesOnDisk().reduce(0) { $0 + $1.size }
    }

    // MARK: Helpers

    private struct DiskEntry {
        let url: URL
        let name: String
        let size: Int
        let modified: Date
    }

    private func entryURL(forDigest digest: String) -> URL {
        directory.appendingPathComponent("\(digest).\(Self.fileExtension)", isDirectory: false)
    }

    private func removeEntry(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private func entriesOnDisk() -> [DiskEntry] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return [] }

        var entries: [DiskEntry] = []
        for url in urls where url.pathExtension == Self.fileExtension {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.intValue,
                  size >= 0
            else { continue }
            let modified = (attributes[.modificationDate] as? Date) ?? .distantPast
            entries.append(DiskEntry(url: url, name: url.lastPathComponent, size: size, modified: modified))
        }
        return entries
    }

    private func evictIfNeeded() {
        var entries = entriesOnDisk()
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > byteLimit else { return }

        entries.sort { lhs, rhs in
            if lhs.modified != rhs.modified { return lhs.modified < rhs.modified }
            return lhs.name < rhs.name
        }

        for entry in entries where total > byteLimit {
            removeEntry(at: entry.url)
            total -= entry.size
        }
    }

    private static func checksum(keyDigest: String, body: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(keyDigest.utf8))
        hasher.update(data: Data([UInt8(ascii: "\n")]))
        hasher.update(data: body)
        return hexString(hasher.finalize())
    }
}

private func hashLengthPrefixed(_ string: String, into hasher: inout SHA256) {
    let utf8 = Array(string.utf8)
    var length = UInt64(utf8.count).bigEndian
    withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
    hasher.update(data: utf8)
}

private func hexString(_ digest: SHA256.Digest) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    out.reserveCapacity(64)
    for byte in digest {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}
