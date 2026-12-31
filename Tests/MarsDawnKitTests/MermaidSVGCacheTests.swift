import CryptoKit
import Foundation
import Testing
@testable import MarsDawnKit

struct MermaidSVGCacheTests {
    private static let sampleSVG =
        "<svg id=\"mermaid-1\" xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 10 10\"><rect width=\"10\" height=\"10\"/></svg>"

    private func makeTempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("md808-cache-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeKey(
        source: String = "flowchart LR\n  A --> B\n",
        themeID: String = "dawn",
        isDark: Bool = false,
        themeRevision: String = "",
        fontFamily: String = "-apple-system, sans-serif",
        fontSize: String = "14px",
        mermaidVersion: String = MermaidSVGCache.bundledMermaidVersion
    ) -> MermaidSVGCacheKey {
        MermaidSVGCacheKey(
            source: source,
            themeID: themeID,
            isDark: isDark,
            themeRevision: themeRevision,
            fontFamily: fontFamily,
            fontSize: fontSize,
            mermaidVersion: mermaidVersion
        )
    }

    private func entryURL(in directory: URL, for key: MermaidSVGCacheKey) -> URL {
        directory.appendingPathComponent("\(key.digest).mdsvg", isDirectory: false)
    }

    private func signedPayload(for key: MermaidSVGCacheKey, body: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(key.digest.utf8))
        hasher.update(data: Data([UInt8(ascii: "\n")]))
        hasher.update(data: body)
        let checksum = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        var data = Data("mdsvg1\n\(checksum)\n".utf8)
        data.append(body)
        return data
    }

    @Test func hitAndMiss() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = MermaidSVGCache(directory: dir)
        let key = makeKey()

        #expect(await cache.svg(for: key) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.path), "a miss must not create the directory")
        #expect(await cache.totalBytes() == 0)

        let stored = await cache.store(Self.sampleSVG, for: key)
        #expect(stored)
        #expect(await cache.svg(for: key) == Self.sampleSVG)
        #expect(await cache.totalBytes() == MermaidSVGCache.headerByteCount + Data(Self.sampleSVG.utf8).count)
    }

    @Test func keyIsolationForEveryFieldAndLengthPrefixBoundaries() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = MermaidSVGCache(directory: dir)
        let base = makeKey()
        #expect(await cache.store(Self.sampleSVG, for: base))

        let variants: [(String, MermaidSVGCacheKey)] = [
            ("source", makeKey(source: "flowchart LR\n  A --> C\n")),
            ("themeID", makeKey(themeID: "classic")),
            ("isDark", makeKey(isDark: true)),
            ("themeRevision", makeKey(themeRevision: "rev-2")),
            ("fontFamily", makeKey(fontFamily: "Georgia, serif")),
            ("fontSize", makeKey(fontSize: "16px")),
            ("mermaidVersion", makeKey(mermaidVersion: "12.0.1")),
        ]
        for (field, variant) in variants {
            #expect(variant.digest != base.digest, "changing \(field) must change digest")
            #expect(await cache.svg(for: variant) == nil, "changing \(field) must miss")
        }

        // Length-prefix boundary collision checks: concatenating fields without lengths would match.
        let keyA = makeKey(themeID: "ab", themeRevision: "", fontFamily: "c")
        let keyB = makeKey(themeID: "a", themeRevision: "", fontFamily: "bc")
        #expect(keyA.digest != keyB.digest)
        let svgA = "<svg><title>A</title></svg>"
        let svgB = "<svg><title>B</title></svg>"
        #expect(await cache.store(svgA, for: keyA))
        #expect(await cache.store(svgB, for: keyB))
        #expect(await cache.svg(for: keyA) == svgA)
        #expect(await cache.svg(for: keyB) == svgB)

        let keyC = makeKey(source: "ab", themeID: "c")
        let keyD = makeKey(source: "a", themeID: "bc")
        #expect(keyC.digest != keyD.digest)
    }

    @Test func byteLimitEvictsLeastRecentlyUsedFirst() async throws {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let svg1 = "<svg><title>One-1111111111</title></svg>"
        let svg2 = "<svg><title>Two-2222222222</title></svg>"
        let svg3 = "<svg><title>Thr-3333333333</title></svg>"
        let oneEntrySize = MermaidSVGCache.headerByteCount + Data(svg1.utf8).count
        // Room for two entries, not three.
        let cache = MermaidSVGCache(directory: dir, byteLimit: oneEntrySize * 2 + 10)

        let k1 = makeKey(source: "d1")
        let k2 = makeKey(source: "d2")
        let k3 = makeKey(source: "d3")

        #expect(await cache.store(svg1, for: k1))
        #expect(await cache.store(svg2, for: k2))

        // Pin explicit modification dates so LRU order is deterministic: k1 oldest, k2 middle.
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: entryURL(in: dir, for: k1).path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-200)], ofItemAtPath: entryURL(in: dir, for: k2).path)

        // Reading k1 refreshes its modification date, making k2 the least recently used.
        #expect(await cache.svg(for: k1) == svg1)
        // Re-set k1 explicitly to newer than k2 in case the filesystem has coarse mtime granularity.
        let k1Attrs = try FileManager.default.attributesOfItem(atPath: entryURL(in: dir, for: k1).path)
        let k1Modified = try #require(k1Attrs[.modificationDate] as? Date)
        #expect(k1Modified > now.addingTimeInterval(-100), "a cache hit must refresh modification date")

        // Storing k3 pushes total over byteLimit and must evict k2 (oldest), keeping k1 and k3.
        #expect(await cache.store(svg3, for: k3))
        #expect(await cache.svg(for: k2) == nil, "oldest entry should be evicted")
        #expect(await cache.svg(for: k1) == svg1, "recently hit entry should survive")
        #expect(await cache.svg(for: k3) == svg3, "newly stored entry should survive")
        #expect(await cache.totalBytes() <= oneEntrySize * 2 + 10)
    }

    @Test func entryAndTotalByteLimitsAreEnforced() async {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = makeKey()
        let smallEntryCache = MermaidSVGCache(directory: dir, byteLimit: 1024 * 1024, entryByteLimit: 20)
        #expect(await smallEntryCache.store(Self.sampleSVG, for: key) == false)
        #expect(await smallEntryCache.svg(for: key) == nil)
        #expect(await smallEntryCache.totalBytes() == 0)

        let smallTotalCache = MermaidSVGCache(directory: dir, byteLimit: 80, entryByteLimit: 1024)
        #expect(await smallTotalCache.store(Self.sampleSVG, for: key) == false)
        #expect(await smallTotalCache.svg(for: key) == nil)
    }

    @Test func removeAllKeepsUnrelatedFiles() async throws {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = MermaidSVGCache(directory: dir)
        let k1 = makeKey(source: "a")
        let k2 = makeKey(source: "b")
        #expect(await cache.store(Self.sampleSVG, for: k1))
        #expect(await cache.store(Self.sampleSVG, for: k2))

        let unrelatedFile = dir.appendingPathComponent("notes.txt")
        let unrelatedDir = dir.appendingPathComponent("keep-dir", isDirectory: true)
        try Data("keep".utf8).write(to: unrelatedFile)
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)

        try await cache.removeAll()
        #expect(await cache.totalBytes() == 0)
        #expect(await cache.svg(for: k1) == nil)
        #expect(await cache.svg(for: k2) == nil)
        #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))
        #expect(FileManager.default.fileExists(atPath: unrelatedDir.path))
    }

    @Test func removeItemIfPresentHandlesMissingExistingAndPermissionError() throws {
        let dir = makeTempDirectory()
        let lockedDir = dir.appendingPathComponent("locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)

        let missing = dir.appendingPathComponent("missing.mdsvg")
        #expect(throws: Never.self) {
            try MermaidSVGCache.removeItemIfPresent(at: missing)
        }

        let existing = dir.appendingPathComponent("existing.mdsvg")
        try Data("x".utf8).write(to: existing)
        try MermaidSVGCache.removeItemIfPresent(at: existing)
        #expect(!FileManager.default.fileExists(atPath: existing.path))

        let lockedFile = lockedDir.appendingPathComponent("locked.mdsvg")
        try Data("x".utf8).write(to: lockedFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: lockedDir.path)
        #expect(throws: (any Error).self) {
            try MermaidSVGCache.removeItemIfPresent(at: lockedFile)
        }
    }

    struct TaintedCase: Sendable, CustomTestStringConvertible {
        let name: String
        let svg: String
        var testDescription: String { name }
    }

    static let taintedCases: [TaintedCase] = [
        TaintedCase(name: "script element", svg: "<svg><script>alert(1)</script></svg>"),
        TaintedCase(name: "onload attribute", svg: "<svg onload=\"alert(1)\"></svg>"),
        TaintedCase(name: "external href", svg: "<svg><use href=\"https://evil.example/x.svg#a\"/></svg>"),
        TaintedCase(name: "external url in style", svg: "<svg><style>a { background: url(https://evil.example/x); }</style></svg>"),
        TaintedCase(name: "@import in style", svg: "<svg><style>@import \"https://evil.example/a.css\";</style></svg>"),
    ]

    @Test(arguments: MermaidSVGCacheTests.taintedCases)
    func taintedFileWithCorrectChecksumReadsAsNilAndIsDeleted(_ tainted: TaintedCase) async throws {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let cache = MermaidSVGCache(directory: dir)
        let key = makeKey(source: tainted.name)
        let url = entryURL(in: dir, for: key)

        // Write a file with valid magic and a recomputed valid checksum directly on disk.
        let payload = signedPayload(for: key, body: Data(tainted.svg.utf8))
        try payload.write(to: url)
        #expect(FileManager.default.fileExists(atPath: url.path))

        #expect(await cache.svg(for: key) == nil, "gate must reject \(tainted.name) on read")
        #expect(!FileManager.default.fileExists(atPath: url.path), "rejected entry must be deleted")
    }

    @Test func corruptedAndSpecialFilesReadAsNilWithoutCrashing() async throws {
        let dir = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let entryLimit = 256
        let cache = MermaidSVGCache(directory: dir, byteLimit: 64 * 1024, entryByteLimit: entryLimit)

        // 1. Truncated
        let kTrunc = makeKey(source: "truncated")
        try Data("mdsvg1\n1234".utf8).write(to: entryURL(in: dir, for: kTrunc))
        #expect(await cache.svg(for: kTrunc) == nil)
        #expect(!FileManager.default.fileExists(atPath: entryURL(in: dir, for: kTrunc).path))

        // 2. Wrong magic
        let kMagic = makeKey(source: "wrong-magic")
        var badMagic = signedPayload(for: kMagic, body: Data(Self.sampleSVG.utf8))
        badMagic[5] = UInt8(ascii: "9")
        try badMagic.write(to: entryURL(in: dir, for: kMagic))
        #expect(await cache.svg(for: kMagic) == nil)
        #expect(!FileManager.default.fileExists(atPath: entryURL(in: dir, for: kMagic).path))

        // 3. Bad checksum
        let kChecksum = makeKey(source: "bad-checksum")
        var badChecksum = signedPayload(for: kChecksum, body: Data(Self.sampleSVG.utf8))
        badChecksum[10] = badChecksum[10] == UInt8(ascii: "0") ? UInt8(ascii: "1") : UInt8(ascii: "0")
        try badChecksum.write(to: entryURL(in: dir, for: kChecksum))
        #expect(await cache.svg(for: kChecksum) == nil)
        #expect(!FileManager.default.fileExists(atPath: entryURL(in: dir, for: kChecksum).path))

        // 4. Non-UTF-8 bytes with a valid checksum
        let kNonUTF8 = makeKey(source: "non-utf8")
        let invalidUTF8 = Data([0x3C, 0x73, 0x76, 0x67, 0x3E, 0xFF, 0xFE, 0x3C, 0x2F, 0x73, 0x76, 0x67, 0x3E])
        try signedPayload(for: kNonUTF8, body: invalidUTF8).write(to: entryURL(in: dir, for: kNonUTF8))
        #expect(await cache.svg(for: kNonUTF8) == nil)
        #expect(!FileManager.default.fileExists(atPath: entryURL(in: dir, for: kNonUTF8).path))

        // 5. Oversized file (> entryByteLimit + header)
        let kOversized = makeKey(source: "oversized")
        let bigSVG = "<svg><title>" + String(repeating: "a", count: entryLimit + 64) + "</title></svg>"
        try signedPayload(for: kOversized, body: Data(bigSVG.utf8)).write(to: entryURL(in: dir, for: kOversized))
        #expect(await cache.svg(for: kOversized) == nil)
        #expect(!FileManager.default.fileExists(atPath: entryURL(in: dir, for: kOversized).path))

        // 6. Directory at the entry path
        let kDir = makeKey(source: "directory")
        let dirEntryURL = entryURL(in: dir, for: kDir)
        try FileManager.default.createDirectory(at: dirEntryURL, withIntermediateDirectories: true)
        #expect(await cache.svg(for: kDir) == nil)
        #expect(!FileManager.default.fileExists(atPath: dirEntryURL.path))

        // 7. Symlink at the entry path pointing to a valid signed file outside the cache
        let kSym = makeKey(source: "symlink")
        let outsideTarget = dir.appendingPathComponent("outside-target.txt")
        try signedPayload(for: kSym, body: Data(Self.sampleSVG.utf8)).write(to: outsideTarget)
        let symlinkURL = entryURL(in: dir, for: kSym)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideTarget)
        #expect(await cache.svg(for: kSym) == nil)
        #expect((try? FileManager.default.attributesOfItem(atPath: symlinkURL.path)) == nil, "symlink entry must be deleted")
        #expect(FileManager.default.fileExists(atPath: outsideTarget.path), "symlink target must remain intact")
    }

    @Test func bundledMermaidVersionMatchesLicenseRecord() throws {
        let record = try VendoredMermaidTests.record()
        let recorded = try #require(record.split(separator: "\n").first.flatMap { line in
            line.hasPrefix("Mermaid ") ? String(line.dropFirst("Mermaid ".count)) : nil
        })
        #expect(MermaidSVGCache.bundledMermaidVersion == recorded)
    }
}
