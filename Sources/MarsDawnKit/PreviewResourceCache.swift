import Foundation
import os

/// In-process cache of bundled preview resource bytes keyed by file URL.
///
/// The bundled Preview files (`index.html`, `preview.js`, `preview.css`, vendor bundles and fonts)
/// are immutable for the lifetime of the process, so reading each file once avoids repeated disk
/// I/O across tabs, reloads and exports. Failed reads are not cached.
final class PreviewResourceCache: Sendable {
    typealias Reader = @Sendable (URL) throws -> Data

    static let shared = PreviewResourceCache()

    private let reader: Reader
    private let entries = OSAllocatedUnfairLock(initialState: [URL: Data]())

    init(reader: @escaping Reader = { try Data(contentsOf: $0, options: .mappedIfSafe) }) {
        self.reader = reader
    }

    func data(for url: URL) -> Data? {
        let key = url.standardizedFileURL
        return entries.withLock { cache in
            if let cached = cache[key] { return cached }
            guard let data = try? reader(key) else { return nil }
            cache[key] = data
            return data
        }
    }
}
