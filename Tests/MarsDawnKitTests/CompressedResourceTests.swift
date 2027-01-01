import CryptoKit
import Dispatch
import Foundation
import os
import Testing
import WebKit
@testable import MarsDawnKit

/// Verifies LZFSE-compressed vendored JS resources, `CompressedResourceStore` semantics, and
/// `PreviewSchemeHandler` serving (mars-dawn#807).
struct CompressedResourceTests {
    static let vendoredFiles: [(name: String, sha256: String)] = [
        ("mermaid.min.js", "28fca7ae6ebc7ed7bb63bde63136a74bfef14f296a57e403657eeb8b32836073"),
        ("katex.min.js", "10a91b479cd927446ceb60409fb0d72b5d0d05eaf446c9e52fafd64058c84540"),
        ("highlight.min.js", "8ab71eb09c51f501e5e25157d9cff100e46cc29bcbfc744d0b746d451fca7f53"),
        ("js-yaml.umd.min.js", "02970a652376ad653ff069c606ee7440b0514f52ed94a98426cb52426c8e5a02"),
    ]

    static var vendorURL: URL { VendoredKatexTests.vendorURL }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("compressed-resource-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func compress(_ data: Data) throws -> Data {
        try (data as NSData).compressed(using: .lzfse) as Data
    }

    @Test func sourceTreeShipsOnlyCompressedFilesAndDecompressesToExpectedDigests() throws {
        let fm = FileManager.default
        let store = CompressedResourceStore()
        for (name, expectedDigest) in Self.vendoredFiles {
            let rawURL = Self.vendorURL.appendingPathComponent(name)
            let compressedURL = rawURL.appendingPathExtension(CompressedResourceStore.fileExtension)
            #expect(!fm.fileExists(atPath: rawURL.path), "uncompressed \(name) should not be in source tree")
            #expect(fm.fileExists(atPath: compressedURL.path), "missing \(name).lzfse in source tree")
            let data = try store.data(for: rawURL)
            #expect(Self.sha256(data) == expectedDigest, "\(name) digest mismatch")
        }
    }

    @Test func builtBundleShipsOnlyCompressedFilesAndDecompressesToExpectedDigests() throws {
        let previewRoot = try #require(Bundle.module.url(forResource: "Preview", withExtension: nil))
        let vendor = previewRoot.appendingPathComponent("vendor")
        let fm = FileManager.default
        let store = CompressedResourceStore()
        for (name, expectedDigest) in Self.vendoredFiles {
            let rawURL = vendor.appendingPathComponent(name)
            let compressedURL = rawURL.appendingPathExtension(CompressedResourceStore.fileExtension)
            #expect(!fm.fileExists(atPath: rawURL.path), "uncompressed \(name) should not be in built bundle")
            #expect(fm.fileExists(atPath: compressedURL.path), "missing \(name).lzfse in built bundle")
            let data = try store.data(for: rawURL)
            #expect(Self.sha256(data) == expectedDigest, "bundled \(name) digest mismatch")
        }
    }

    @Test func cacheHitReadsCompressedFileOnce() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data(String(repeating: "console.log('marsdawn');\n", count: 200).utf8)
        let rawURL = dir.appendingPathComponent("sample.js")
        try Self.compress(payload).write(to: rawURL.appendingPathExtension(CompressedResourceStore.fileExtension))

        let reads = OSAllocatedUnfairLock(initialState: [URL]())
        let store = CompressedResourceStore { url in
            reads.withLock { $0.append(url) }
            return try Data(contentsOf: url)
        }

        let first = try store.data(for: rawURL)
        let countAfterFirst = reads.withLock { $0.count }
        let second = try store.data(for: rawURL)

        #expect(first == payload)
        #expect(second == first)
        let allReads = reads.withLock { $0 }
        #expect(allReads.count == countAfterFirst)
        #expect(allReads.filter { $0.pathExtension == CompressedResourceStore.fileExtension }.count == 1)
    }

    @Test func concurrentCallsReadCompressedFileOnce() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let payload = Data(String(repeating: "export const value = 42;\n", count: 1000).utf8)
        let rawURL = dir.appendingPathComponent("concurrent.js")
        try Self.compress(payload).write(to: rawURL.appendingPathExtension(CompressedResourceStore.fileExtension))

        let compressedReads = OSAllocatedUnfairLock(initialState: 0)
        let results = OSAllocatedUnfairLock(initialState: [Data]())
        let store = CompressedResourceStore { url in
            if url.pathExtension == CompressedResourceStore.fileExtension {
                compressedReads.withLock { $0 += 1 }
            }
            return try Data(contentsOf: url)
        }

        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            if let data = try? store.data(for: rawURL) {
                results.withLock { $0.append(data) }
            }
        }

        #expect(compressedReads.withLock { $0 } == 1)
        let collected = results.withLock { $0 }
        #expect(collected.count == 16)
        #expect(collected.allSatisfy { $0 == payload })
    }

    @Test func uncompressedFileIsReturnedAsIsAndNotCached() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rawURL = dir.appendingPathComponent("rollback.js")
        let uncompressed = Data("window.version = 1;".utf8)
        let compressedOther = Data("window.version = 999;".utf8)
        try uncompressed.write(to: rawURL)
        try Self.compress(compressedOther).write(to: rawURL.appendingPathExtension(CompressedResourceStore.fileExtension))

        let store = CompressedResourceStore()
        #expect(try store.data(for: rawURL) == uncompressed)

        let updated = Data("window.version = 2;".utf8)
        try updated.write(to: rawURL)
        #expect(try store.data(for: rawURL) == updated)
    }

    @Test func missingCorruptAndTruncatedThrowAndAreNotCached() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rawURL = dir.appendingPathComponent("broken.js")
        let compressedURL = rawURL.appendingPathExtension(CompressedResourceStore.fileExtension)
        let store = CompressedResourceStore()

        // Missing file.
        #expect(throws: (any Error).self) {
            _ = try store.data(for: rawURL)
        }

        // Corrupt file (garbage bytes).
        try Data("not a valid lzfse stream".utf8).write(to: compressedURL)
        #expect(throws: (any Error).self) {
            _ = try store.data(for: rawURL)
        }

        // Truncated compressed stream.
        // Explicit types: the CI compiler gives up type-checking this as one inferred expression.
        let bytes: [UInt8] = (0..<4096).map { (index: Int) -> UInt8 in
            let mixed: Int = index * 31 + index / 17
            return UInt8(mixed & 0xFF)
        }
        let payload = Data(bytes)
        let validCompressed = try Self.compress(payload)
        #expect(validCompressed.count > 16)
        try validCompressed.prefix(validCompressed.count / 2).write(to: compressedURL)
        #expect(throws: (any Error).self) {
            _ = try store.data(for: rawURL)
        }

        // Fixing the file makes the next call on the same store succeed.
        try validCompressed.write(to: compressedURL)
        #expect(try store.data(for: rawURL) == payload)
    }

    #if os(macOS)
    @MainActor
    @Test func previewSchemeHandlerServesAllCompressedVendorFiles() throws {
        let handler = PreviewSchemeHandler()
        let webView = WKWebView(frame: .zero)
        for (name, expectedDigest) in Self.vendoredFiles {
            let url = try #require(URL(string: "\(PreviewSchemeHandler.scheme)://preview/vendor/\(name)"))
            let task = FakeSchemeTask(url: url)
            handler.webView(webView, start: task)
            #expect(task.finished, "\(name) did not finish")
            #expect(task.error == nil, "\(name) failed with \(String(describing: task.error))")
            #expect(task.status == 200, "\(name) status")
            #expect(task.header("Content-Type") == "text/javascript", "\(name) content type")
            #expect(task.header("Content-Length") == "\(task.body.count)", "\(name) content length")
            #expect(Self.sha256(task.body) == expectedDigest, "\(name) body digest")
        }
    }

    @MainActor
    @Test func previewSchemeHandlerFailsTaskOnCorruptOrMissingCompressedFile() throws {
        let root = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vendor = root.appendingPathComponent("vendor", isDirectory: true)
        try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: true)
        try Data("garbage lzfse".utf8).write(
            to: vendor.appendingPathComponent("corrupt.min.js").appendingPathExtension(CompressedResourceStore.fileExtension)
        )

        let handler = PreviewSchemeHandler(rootURL: root)
        let webView = WKWebView(frame: .zero)
        for path in ["/vendor/corrupt.min.js", "/vendor/missing.min.js"] {
            let url = try #require(URL(string: "\(PreviewSchemeHandler.scheme)://preview\(path)"))
            let task = FakeSchemeTask(url: url)
            handler.webView(webView, start: task)
            #expect(task.response == nil, "unexpected response for \(path)")
            #expect(task.body.isEmpty, "unexpected body for \(path)")
            #expect(!task.finished, "unexpected finish for \(path)")
            #expect((task.error as? URLError)?.code == .fileDoesNotExist, "expected fileDoesNotExist for \(path)")
        }
    }
    #endif
}
