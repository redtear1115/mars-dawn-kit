#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit
@testable import MarsDawnKit

/// Opt-in timing harness for cold Mermaid WebKit rendering vs. `MermaidSVGCache` store/read.
/// Enable with `MARSDAWN_MERMAID_MEASURE=1`.
@MainActor
@Suite(
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["MARSDAWN_MERMAID_MEASURE"] == "1"),
    .timeLimit(.minutes(5))
)
struct MermaidSVGCacheMeasurementTests {
    private func loadedPreview() async throws -> PreviewWKWebView {
        let webView = PreviewWKWebView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 800),
            configuration: PreviewWebView.makeConfiguration()
        )
        webView.applyContentRuleList(try await PreviewContentRules.ruleList(allowRemoteImages: false))
        #expect(webView.load(URLRequest(url: PreviewSchemeHandler.pageURL(theme: .dawn))) != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!webView.isLoading)
        return webView
    }

    private func milliseconds(_ duration: Duration) -> String {
        let ms = Double(duration.components.seconds) * 1000.0
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000.0
        return String(format: "%.2f", ms)
    }

    @Test func measureColdRenderVsDiskCache() async throws {
        let clock = ContinuousClock()
        for count in [1, 10, 50] {
            let sources = (0..<count).map { index in
                "flowchart LR\n  S\(index)A[Start \(index)] --> S\(index)B[Process \(index)]\n  S\(index)B --> S\(index)C[Done \(index)]\n"
            }
            let markdown = sources.map { "```mermaid\n\($0)```" }.joined(separator: "\n\n") + "\n"
            let html = MarkdownRenderer.render(markdown)
            let lineCount = markdown.split(separator: "\n", omittingEmptySubsequences: false).count

            let webView = try await loadedPreview()
            let coldStart = clock.now
            _ = try await webView.evaluateJavaScript(PreviewWebView.updateScript(html: html, lineCount: lineCount))
            _ = try? await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)
            let coldDuration = clock.now - coldStart

            let rawSVGs = try await webView.callAsyncJavaScript(
                "return [...document.querySelectorAll('#content .mermaid-block')].map((b) => b._mdSVG ?? '');",
                contentWorld: .page
            )
            let svgs = try #require(rawSVGs as? [String])
            #expect(svgs.count == count)
            #expect(svgs.allSatisfy { !$0.isEmpty })

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("md808-measure-\(count)-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let cache = MermaidSVGCache(directory: dir)
            let keys = sources.map {
                MermaidSVGCacheKey(source: $0, themeID: "dawn", isDark: false, fontFamily: "-apple-system, sans-serif")
            }

            let storeStart = clock.now
            for (key, svg) in zip(keys, svgs) {
                #expect(await cache.store(svg, for: key))
            }
            let storeDuration = clock.now - storeStart

            let readStart = clock.now
            for (key, svg) in zip(keys, svgs) {
                #expect(await cache.svg(for: key) == svg)
            }
            let readDuration = clock.now - readStart

            let totalBytes = await cache.totalBytes()
            print(
                "[MermaidSVGCache measure] n=\(count) "
                + "coldWebKit=\(milliseconds(coldDuration))ms "
                + "cacheStore=\(milliseconds(storeDuration))ms "
                + "cacheReadHit=\(milliseconds(readDuration))ms "
                + "diskBytes=\(totalBytes)"
            )
        }
    }
}
#endif
