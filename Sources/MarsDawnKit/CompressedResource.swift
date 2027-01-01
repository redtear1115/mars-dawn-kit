import Foundation
import os

/// Reads bundled preview resources, transparently decompressing LZFSE-compressed files and caching
/// the decompressed bytes in memory for the life of the process (mars-dawn#807).
final class CompressedResourceStore: Sendable {
    static let shared = CompressedResourceStore()
    static let fileExtension = "lzfse"

    private let reader: @Sendable (URL) throws -> Data
    private let cache = OSAllocatedUnfairLock(initialState: [URL: Data]())

    init(reader: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.reader = reader
    }

    func data(for url: URL) throws -> Data {
        let key = url.standardizedFileURL
        if let cached = cache.withLock({ $0[key] }) {
            return cached
        }
        if let raw = try? reader(url) {
            return raw
        }
        let compressedURL = url.appendingPathExtension(Self.fileExtension)
        let reader = self.reader
        return try cache.withLock { store in
            if let cached = store[key] {
                return cached
            }
            let compressed = try reader(compressedURL)
            let decompressed = try (compressed as NSData).decompressed(using: .lzfse) as Data
            store[key] = decompressed
            return decompressed
        }
    }
}
