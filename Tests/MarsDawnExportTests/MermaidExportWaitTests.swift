#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit
@testable import MarsDawnExport
@testable import MarsDawnKit

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MermaidExportWaitTests {
    private let markdown = """
    ```mermaid
    flowchart LR
      A --> B
    ```
    """

    @Test func exportedPageSkipsThePaintWait() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        addPaintCounters(to: exporter.webView)

        try await exporter.prepare(markdown: markdown, theme: .dawn)

        #expect(exporter.diagramErrors.isEmpty)
        #expect(try await renderedDiagramCount(in: exporter.webView) == 1)
        #expect(try await paintTimerCount(in: exporter.webView) == 0)
    }

    @Test func previewPageStillWaitsForFirstPaint() async throws {
        let webView = PreviewWKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 800),
                                       configuration: PreviewWebView.makeConfiguration())
        addPaintCounters(to: webView)
        webView.applyContentRuleList(try await PreviewContentRules.ruleList(allowRemoteImages: false))
        #expect(webView.load(URLRequest(url: PreviewSchemeHandler.pageURL(theme: .dawn))) != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!webView.isLoading)

        _ = try await webView.evaluateJavaScript(
            PreviewWebView.updateScript(html: MarkdownRenderer.render(markdown), lineCount: 40)
        )
        _ = try await webView.callAsyncJavaScript("await MarsDawn.idle(); return true;", contentWorld: .page)

        #expect(try await paintTimerCount(in: webView) == 1)
        #expect(try await renderedDiagramCount(in: webView) == 1)
    }

    private func addPaintCounters(to webView: WKWebView) {
        let script = WKUserScript(source: """
        (() => {
          const setTimeout = window.setTimeout.bind(window);
          window.__paintTimers = 0;
          window.setTimeout = (callback, delay, ...args) => {
            if (delay === 150) window.__paintTimers++;
            return setTimeout(callback, delay, ...args);
          };
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        webView.configuration.userContentController.addUserScript(script)
    }

    private func paintTimerCount(in webView: WKWebView) async throws -> Int? {
        try await webView.callAsyncJavaScript("return window.__paintTimers;", contentWorld: .page) as? Int
    }

    private func renderedDiagramCount(in webView: WKWebView) async throws -> Int? {
        try await webView.callAsyncJavaScript(
            #"return document.querySelectorAll(".mermaid-block.rendered svg").length;"#, contentWorld: .page
        ) as? Int
    }
}
#endif
