import Foundation
import os
import Testing
@testable import MarsDawnKit

#if os(macOS)
import WebKit
#endif

/// `PreviewResourceCache` reads each bundled preview file once per process, never caches failures,
/// coalesces concurrent reads, and backs `PreviewSchemeHandler` while per-request transforms stay
/// per request (mars-dawn#805).
struct PreviewResourceCacheTests {
    @Test func sameURLIsReadOnce() {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let expected = Data("preview-bytes".utf8)
        let cache = PreviewResourceCache { _ in
            reads.withLock { $0 += 1 }
            return expected
        }
        let url = URL(fileURLWithPath: "/tmp/preview-cache-\(UUID().uuidString)/preview.js")
        let unstandardized = url.deletingLastPathComponent()
            .appendingPathComponent("sub")
            .appendingPathComponent("..")
            .appendingPathComponent("preview.js")

        #expect(cache.data(for: url) == expected)
        #expect(cache.data(for: url) == expected)
        #expect(cache.data(for: unstandardized) == expected)
        #expect(reads.withLock { $0 } == 1)
    }

    @Test func failedReadIsNotCached() {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let recovered = Data("recovered".utf8)
        let cache = PreviewResourceCache { _ in
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                throw URLError(.fileDoesNotExist)
            }
            return recovered
        }
        let url = URL(fileURLWithPath: "/tmp/preview-cache-retry-\(UUID().uuidString)/preview.js")

        #expect(cache.data(for: url) == nil)
        #expect(cache.data(for: url) == recovered)
        #expect(cache.data(for: url) == recovered)
        #expect(attempts.withLock { $0 } == 2)
    }

    @Test func concurrentReadsOfSameURLReadOnce() {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let payload = Data("shared-bytes".utf8)
        let cache = PreviewResourceCache { _ in
            reads.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.03)
            return payload
        }
        let url = URL(fileURLWithPath: "/tmp/preview-cache-concurrent-\(UUID().uuidString)/katex.min.js")
        let results = OSAllocatedUnfairLock(initialState: [Data?]())

        DispatchQueue.concurrentPerform(iterations: 20) { _ in
            let data = cache.data(for: url)
            results.withLock { $0.append(data) }
        }

        let collected = results.withLock { $0 }
        #expect(collected.count == 20)
        #expect(collected.allSatisfy { $0 == payload })
        #expect(reads.withLock { $0 } == 1)
    }

    #if os(macOS)
    @MainActor
    @Test func schemeHandlerServesBundledFilesThroughCache() throws {
        let counts = OSAllocatedUnfairLock(initialState: [String: Int]())
        let cache = PreviewResourceCache { url in
            counts.withLock { $0[url.lastPathComponent, default: 0] += 1 }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        let handler = PreviewSchemeHandler(rootURL: PreviewSchemeHandler.bundledRootURL, cache: cache)
        let webView = WKWebView(frame: .zero)

        func serve(_ pathAndQuery: String) throws -> FakeSchemeTask {
            let url = try #require(URL(string: "\(PreviewSchemeHandler.scheme)://preview\(pathAndQuery)"))
            let task = FakeSchemeTask(url: url)
            handler.webView(webView, start: task)
            return task
        }

        let firstJS = try serve("/preview.js")
        let secondJS = try serve("/preview.js")
        #expect(firstJS.status == 200)
        #expect(secondJS.status == 200)
        #expect(!firstJS.body.isEmpty)
        #expect(firstJS.body == secondJS.body)

        // index.html is read once from disk, while its CSP token is filled per request.
        let blockedPage = try serve("/index.html?theme=dawn")
        let allowedPage = try serve("/index.html?theme=dawn&remote-images=1")
        #expect(blockedPage.status == 200)
        #expect(allowedPage.status == 200)
        let blockedText = String(decoding: blockedPage.body, as: UTF8.self)
        let allowedText = String(decoding: allowedPage.body, as: UTF8.self)
        #expect(!blockedText.contains("https:"))
        #expect(allowedText.contains("https:"))

        // preview.css is read once from disk, while theme rules stay spliced per request.
        let firstCSS = try serve("/preview.css")
        let secondCSS = try serve("/preview.css")
        #expect(firstCSS.status == 200)
        #expect(secondCSS.status == 200)
        #expect(!String(decoding: firstCSS.body, as: UTF8.self).contains(PreviewSchemeHandler.themeRulesMarker))

        // themes.css is generated per request and never enters the file cache.
        let themesCSS = try serve("/themes.css")
        #expect(themesCSS.status == 200)
        #expect(!themesCSS.body.isEmpty)

        let recorded = counts.withLock { $0 }
        #expect(recorded["preview.js"] == 1)
        #expect(recorded["index.html"] == 1)
        #expect(recorded["preview.css"] == 1)
        #expect(recorded["themes.css"] == nil)
    }
    #endif
}
