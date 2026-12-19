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

    @Test func whenIdleReturnsWithoutTouchingThePage() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: markdown, theme: .dawn)
        let webView = exporter.webView

        // Make the rendered diagram tall enough that refreshing fold controls would add a button.
        _ = try await webView.evaluateJavaScript(#"document.querySelector(".mermaid-block.rendered").style.minHeight = "200vh";"#)
        let foldCount = #"document.querySelectorAll(".md-fold-block").length"#
        let before = try await webView.evaluateJavaScript(foldCount) as? Int
        let result = try await webView.callAsyncJavaScript("return await MarsDawn.whenIdle();", contentWorld: .page) as? Int
        let after = try await webView.evaluateJavaScript(foldCount) as? Int

        #expect(result == 1)
        #expect(before == 0)
        #expect(after == before)

        // Positive control: this page is one where the old `idle()` does change the DOM, so the
        // check above can fail.
        _ = try await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)
        let afterIdle = try await webView.evaluateJavaScript(foldCount) as? Int
        #expect((afterIdle ?? 0) > 0)
    }

    @Test func aPageThatNeverGoesIdleFailsAtTheDeadline() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)
        try await expectIdleTimeout(in: exporter)
    }

    @Test func aPageWithStuckDiagramsStillFailsAtTheDeadline() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)
        _ = try await exporter.webView.evaluateJavaScript(#"""
        document.querySelector("#content").insertAdjacentHTML("beforeend",
          '<div class="mermaid-block" data-line="1"><pre class="mermaid-source">x</pre></div>');
        """#)
        try await expectIdleTimeout(in: exporter)
    }

    @Test func aTimedOutWaitReleasesTheWebView() async throws {
        final class WebBox { weak var webView: WKWebView? }
        let box = WebBox()
        do {
            let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
            box.webView = exporter.webView
            try await exporter.prepare(markdown: "Text.", theme: .dawn)
            try await expectIdleTimeout(in: exporter)
        }
        // A page call that never returns must not keep the dropped exporter's WebView alive.
        let giveUp = ContinuousClock.now + .seconds(5)
        while box.webView != nil, ContinuousClock.now < giveUp {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(box.webView == nil, "the WebView outlived its exporter after the wait timed out")
    }

    @Test func aDocumentWithADiagramLoadsTheBundleBeforeItsContent() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        addLoadOrderLog(to: exporter.webView)

        try await exporter.prepare(markdown: markdown, theme: .dawn)

        #expect(try await loadOrder(in: exporter.webView) == ["bundle", "content"])
        #expect(exporter.diagramErrors.isEmpty)
        #expect(try await renderedDiagramCount(in: exporter.webView) == 1)
    }

    @Test func aDocumentWithoutADiagramNeverLoadsTheBundle() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        addLoadOrderLog(to: exporter.webView)

        try await exporter.prepare(markdown: "# Title\n\nText, and a `mermaid` mention.\n", theme: .dawn)

        #expect(try await loadOrder(in: exporter.webView) == ["content"])
    }

    private func expectIdleTimeout(in exporter: DocumentExporter) async throws {
        _ = try await exporter.webView.evaluateJavaScript("window.__never = new Promise(() => {}); window.MarsDawn.whenIdle = () => window.__never; void 0;")
        struct Hung: Error {}
        let start = ContinuousClock.now
        do {
            // The outer bound is the test's own: without the race inside `waitForContent` the
            // awaited promise never returns, and this reports the hang after 5 s, not at the limit.
            try await withExportDeadline(start + .seconds(5), timeoutError: Hung()) { @MainActor in
                try await exporter.waitForContent(until: start + .milliseconds(600))
            }
            Issue.record("Expected contentTimedOut, but the page was ready")
        } catch DocumentExporter.ExportError.contentTimedOut {
        } catch is Hung {
            Issue.record("waitForContent hung past its deadline")
        } catch {
            Issue.record("Expected contentTimedOut, got \(error)")
        }
        #expect(start.duration(to: .now) < .seconds(3))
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

    /// Logs, in order, when the Mermaid bundle's script is added to the page and when the first
    /// diagram block (or any text, for a page without one) reaches `#content`.
    private func addLoadOrderLog(to webView: WKWebView) {
        let script = WKUserScript(source: """
        (() => {
          window.__loadOrder = [];
          const appendChild = Node.prototype.appendChild;
          Node.prototype.appendChild = function (node) {
            if (node.tagName === "SCRIPT" && String(node.src).includes("mermaid")) window.__loadOrder.push("bundle");
            return appendChild.call(this, node);
          };
          new MutationObserver((records, observer) => {
            const content = document.querySelector("#content");
            if (content && content.childElementCount > 0) {
              window.__loadOrder.push("content");
              observer.disconnect();
            }
          }).observe(document, { childList: true, subtree: true });
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        webView.configuration.userContentController.addUserScript(script)
    }

    private func loadOrder(in webView: WKWebView) async throws -> [String]? {
        try await webView.callAsyncJavaScript("return window.__loadOrder;", contentWorld: .page) as? [String]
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
