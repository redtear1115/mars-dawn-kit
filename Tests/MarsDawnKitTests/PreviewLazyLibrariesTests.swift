#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit
@testable import MarsDawnKit

/// On-demand loading of KaTeX and highlight.js in the real preview page (mars-dawn#805):
/// plain documents load neither bundle, math and language-fenced code load only what they need,
/// `whenIdle()` waits for both to finish, subsequent updates run synchronously, and the rollback
/// switch restores the eager tags.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct PreviewLazyLibrariesTests {
    private func makeConfiguration(handler: PreviewSchemeHandler) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: PreviewSchemeHandler.scheme)
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        return configuration
    }

    private func loadedPreview(
        configuration: WKWebViewConfiguration = PreviewWebView.makeConfiguration()
    ) async throws -> PreviewWKWebView {
        let webView = PreviewWKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 800),
                                       configuration: configuration)
        webView.applyContentRuleList(try await PreviewContentRules.ruleList(allowRemoteImages: false))
        #expect(webView.load(URLRequest(url: PreviewSchemeHandler.pageURL(theme: .dawn))) != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!webView.isLoading)
        return webView
    }

    private func render(_ markdown: String, in webView: PreviewWKWebView) async throws {
        _ = try await webView.evaluateJavaScript(
            PreviewWebView.updateScript(html: MarkdownRenderer.render(markdown), lineCount: 40)
        )
        _ = try await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)
    }

    private func libraryState(in webView: WKWebView) async throws -> LibraryState {
        let json = try #require(try await webView.callAsyncJavaScript("""
        return JSON.stringify({
          hasKatex: typeof window.katex?.render === "function",
          hasHljs: typeof window.hljs?.highlightElement === "function",
          vendorScripts: document.querySelectorAll('script[src^="vendor/"]').length,
          katexLinks: document.querySelectorAll('link[href*="katex"]').length,
          katexOutputs: document.querySelectorAll("#content .katex").length,
          pendingMath: document.querySelectorAll("#content .math-inline:not(.math-done), #content .math-block:not(.math-done)").length,
          highlightedBlocks: document.querySelectorAll("#content pre > code.hljs").length,
          highlightSpans: document.querySelectorAll("#content pre > code.hljs span[class*='hljs-']").length,
          katexLoading: document.documentElement.classList.contains("katex-loading"),
          hljsLoading: document.documentElement.classList.contains("hljs-loading"),
        });
        """, contentWorld: .page) as? String)
        return try JSONDecoder().decode(LibraryState.self, from: Data(json.utf8))
    }

    @Test func plainDocumentLoadsNeitherLibrary() async throws {
        let webView = try await loadedPreview()
        try await render("# Title\n\nPlain text with `inline code`.\n", in: webView)

        let state = try await libraryState(in: webView)
        #expect(!state.hasKatex)
        #expect(!state.hasHljs)
        #expect(state.vendorScripts == 0)
        #expect(state.katexLinks == 0)
        #expect(!state.katexLoading)
        #expect(!state.hljsLoading)
    }

    @Test func codeFenceWithoutLanguageLoadsNeitherLibrary() async throws {
        let webView = try await loadedPreview()
        try await render("```\nplain code fence\n```\n", in: webView)

        let state = try await libraryState(in: webView)
        #expect(!state.hasKatex)
        #expect(!state.hasHljs)
        #expect(state.vendorScripts == 0)
        #expect(state.katexLinks == 0)
    }

    @Test func mathOnlyLoadsKatexWithoutHighlightJS() async throws {
        let webView = try await loadedPreview()
        try await render("Inline $a^2 + b^2 = c^2$.\n\n$$\n\\frac{1}{2}\n$$\n", in: webView)

        let state = try await libraryState(in: webView)
        #expect(state.hasKatex)
        #expect(state.katexOutputs == 2)
        #expect(state.pendingMath == 0)
        #expect(!state.katexLoading)
        #expect(!state.hasHljs)
        #expect(state.vendorScripts == 1)
        #expect(state.katexLinks == 1)
    }

    @Test func languageCodeOnlyLoadsHighlightJSWithoutKatex() async throws {
        let webView = try await loadedPreview()
        try await render("```swift\nlet answer = 42\n```\n", in: webView)

        let state = try await libraryState(in: webView)
        #expect(state.hasHljs)
        #expect(state.highlightedBlocks == 1)
        #expect(state.highlightSpans > 0)
        #expect(!state.hljsLoading)
        #expect(!state.hasKatex)
        #expect(state.vendorScripts == 1)
        #expect(state.katexLinks == 0)
    }

    @Test func documentWithMathAndLanguageCodeLoadsBoth() async throws {
        let webView = try await loadedPreview()
        try await render("Inline $x^2$.\n\n```swift\nlet x = 1\n```\n", in: webView)

        let state = try await libraryState(in: webView)
        #expect(state.hasKatex)
        #expect(state.katexOutputs == 1)
        #expect(state.pendingMath == 0)
        #expect(state.hasHljs)
        #expect(state.highlightedBlocks == 1)
        #expect(state.highlightSpans > 0)
        #expect(state.vendorScripts == 2)
        #expect(state.katexLinks == 1)
    }

    @Test func mathAddedLaterThroughUpdateBlocksLoadsAndRenders() async throws {
        let webView = try await loadedPreview()
        let first = BlockModel(markdown: "# Title\n\nPlain text.\n")
        let firstApplied = try await webView.evaluateJavaScript(
            PreviewWebView.blockUpdateScript(model: first, previous: nil)
        ) as? Bool
        #expect(firstApplied == true)
        _ = try await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)

        let before = try await libraryState(in: webView)
        #expect(!before.hasKatex)
        #expect(before.vendorScripts == 0)

        let second = BlockModel(markdown: "# Title\n\nPlain text.\n\nAdded $E = mc^2$.\n", previous: first)
        #expect(second.fullUpdateReason == nil)
        let secondApplied = try await webView.evaluateJavaScript(
            PreviewWebView.blockUpdateScript(model: second, previous: first)
        ) as? Bool
        #expect(secondApplied == true)
        _ = try await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)

        let after = try await libraryState(in: webView)
        #expect(after.hasKatex)
        #expect(after.katexOutputs == 1)
        #expect(after.pendingMath == 0)
        #expect(!after.hasHljs)
    }

    @Test func secondUpdateAfterLoadingRendersSynchronously() async throws {
        let webView = try await loadedPreview()
        try await render("First $x^2$.\n\n```swift\nlet a = 1\n```\n", in: webView)

        let secondHTML = MarkdownRenderer.render("Second $y^3$.\n\n```swift\nlet b = 2\n```\n")
        let json = try #require(try await webView.callAsyncJavaScript("""
        MarsDawn.update(html, 10);
        return JSON.stringify({
          katexOutputs: document.querySelectorAll("#content .katex").length,
          pendingMath: document.querySelectorAll("#content .math-inline:not(.math-done), #content .math-block:not(.math-done)").length,
          highlightedBlocks: document.querySelectorAll("#content pre > code.hljs").length,
          highlightSpans: document.querySelectorAll("#content pre > code.hljs span[class*='hljs-']").length,
          katexLoading: document.documentElement.classList.contains("katex-loading"),
          hljsLoading: document.documentElement.classList.contains("hljs-loading"),
          annotation: document.querySelector('#content .math-inline annotation[encoding="application/x-tex"]')?.textContent ?? "",
        });
        """, arguments: ["html": secondHTML], contentWorld: .page) as? String)
        let sync = try JSONDecoder().decode(SyncUpdateState.self, from: Data(json.utf8))
        #expect(sync.katexOutputs == 1)
        #expect(sync.pendingMath == 0)
        #expect(sync.highlightedBlocks == 1)
        #expect(sync.highlightSpans > 0)
        #expect(!sync.katexLoading)
        #expect(!sync.hljsLoading)
        #expect(sync.annotation == "y^3")
    }

    @Test func katexStylesheetPrecedesPreviewStylesheet() async throws {
        let webView = try await loadedPreview()
        try await render("Inline $x^2$.\n", in: webView)

        let hrefs = try #require(try await webView.callAsyncJavaScript("""
        return [...document.head.querySelectorAll('link[rel="stylesheet"]')].map((link) => link.getAttribute("href") ?? "");
        """, contentWorld: .page) as? [String])
        let katexIndex = try #require(hrefs.firstIndex { $0.hasPrefix("vendor/katex.min.css") })
        let previewIndex = try #require(hrefs.firstIndex { $0.hasPrefix("preview.css") })
        #expect(katexIndex < previewIndex, "expected KaTeX CSS before preview.css, got \(hrefs)")

        let colours = try #require(try await webView.callAsyncJavaScript("""
        return [
          getComputedStyle(document.querySelector(".katex")).color,
          getComputedStyle(document.body).color,
        ];
        """, contentWorld: .page) as? [String])
        #expect(colours.count == 2 && colours[0] == colours[1])
    }

    @Test func whenIdleResolvesOnlyAfterLazyRenderingFinishes() async throws {
        let webView = try await loadedPreview()
        let html = MarkdownRenderer.render("Inline $x^2$.\n\n```swift\nlet a = 1\n```\n")
        let json = try #require(try await webView.callAsyncJavaScript("""
        MarsDawn.update(html, 10);
        const loadingBefore = document.documentElement.classList.contains("katex-loading")
          && document.documentElement.classList.contains("hljs-loading");
        const katexBefore = document.querySelectorAll("#content .katex").length;
        const hljsBefore = document.querySelectorAll("#content pre > code.hljs").length;
        await MarsDawn.whenIdle();
        return JSON.stringify({
          loadingBefore,
          katexBefore,
          hljsBefore,
          katexAfter: document.querySelectorAll("#content .katex").length,
          hljsAfter: document.querySelectorAll("#content pre > code.hljs").length,
          highlightSpansAfter: document.querySelectorAll("#content pre > code.hljs span[class*='hljs-']").length,
          loadingAfter: document.documentElement.classList.contains("katex-loading")
            || document.documentElement.classList.contains("hljs-loading"),
          pendingAfter: document.querySelectorAll("#content .math-inline:not(.math-done), #content .math-block:not(.math-done)").length,
        });
        """, arguments: ["html": html], contentWorld: .page) as? String)
        let idle = try JSONDecoder().decode(WhenIdleState.self, from: Data(json.utf8))
        #expect(idle.loadingBefore)
        #expect(idle.katexBefore == 0)
        #expect(idle.hljsBefore == 0)
        #expect(idle.katexAfter == 1)
        #expect(idle.hljsAfter == 1)
        #expect(idle.highlightSpansAfter > 0)
        #expect(!idle.loadingAfter)
        #expect(idle.pendingAfter == 0)
    }

    @Test func eagerSwitchOffPathServesTagsAndLoadsKatexImmediately() async throws {
        let suiteName = "dev.southern-light.marsdawn-kit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        #expect(PreviewSchemeHandler.loadsLibrariesOnDemand(in: defaults) == true)
        defaults.set(true, forKey: PreviewSchemeHandler.loadsLibrariesOnDemandKey)
        #expect(PreviewSchemeHandler.loadsLibrariesOnDemand(in: defaults) == true)
        defaults.set(false, forKey: PreviewSchemeHandler.loadsLibrariesOnDemandKey)
        #expect(PreviewSchemeHandler.loadsLibrariesOnDemand(in: defaults) == false)

        let handler = PreviewSchemeHandler(rootURL: PreviewSchemeHandler.bundledRootURL, loadsLibrariesOnDemand: false)
        let task = FakeSchemeTask(url: try #require(URL(string: "\(PreviewSchemeHandler.scheme)://preview/index.html?theme=dawn")))
        handler.webView(WKWebView(frame: .zero), start: task)
        let servedHTML = String(decoding: task.body, as: UTF8.self)
        let katexCSSRange = try #require(servedHTML.range(of: #"<link rel="stylesheet" href="vendor/katex.min.css">"#))
        let previewCSSRange = try #require(servedHTML.range(of: #"<link rel="stylesheet" href="preview.css">"#))
        let hljsRange = try #require(servedHTML.range(of: #"<script src="vendor/highlight.min.js"></script>"#))
        let katexJSRange = try #require(servedHTML.range(of: #"<script src="vendor/katex.min.js"></script>"#))
        let previewJSRange = try #require(servedHTML.range(of: #"<script src="preview.js"></script>"#))
        #expect(katexCSSRange.lowerBound < previewCSSRange.lowerBound)
        #expect(hljsRange.lowerBound < previewJSRange.lowerBound)
        #expect(katexJSRange.lowerBound < previewJSRange.lowerBound)

        let webView = try await loadedPreview(configuration: makeConfiguration(handler: handler))
        let initial = try await libraryState(in: webView)
        #expect(initial.hasKatex)
        #expect(initial.hasHljs)

        let html = MarkdownRenderer.render("Inline $x^2$.\n\n```swift\nlet n = 1\n```\n")
        let json = try #require(try await webView.callAsyncJavaScript("""
        MarsDawn.update(html, 10);
        return JSON.stringify({
          katexOutputs: document.querySelectorAll("#content .katex").length,
          pendingMath: document.querySelectorAll("#content .math-inline:not(.math-done), #content .math-block:not(.math-done)").length,
          highlightedBlocks: document.querySelectorAll("#content pre > code.hljs").length,
          highlightSpans: document.querySelectorAll("#content pre > code.hljs span[class*='hljs-']").length,
          katexLoading: document.documentElement.classList.contains("katex-loading"),
          hljsLoading: document.documentElement.classList.contains("hljs-loading"),
          annotation: document.querySelector('#content .math-inline annotation[encoding="application/x-tex"]')?.textContent ?? "",
        });
        """, arguments: ["html": html], contentWorld: .page) as? String)
        let sync = try JSONDecoder().decode(SyncUpdateState.self, from: Data(json.utf8))
        #expect(sync.katexOutputs == 1)
        #expect(sync.pendingMath == 0)
        #expect(sync.highlightedBlocks == 1)
        #expect(sync.highlightSpans > 0)
        #expect(!sync.katexLoading)
        #expect(!sync.hljsLoading)
        #expect(sync.annotation == "x^2")
    }

    @Test func failedKatexLoadStillMarksMathDoneAndClearsLoadingClass() async throws {
        let failingCache = PreviewResourceCache { url in
            if url.lastPathComponent == "katex.min.js" {
                throw URLError(.fileDoesNotExist)
            }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        let handler = PreviewSchemeHandler(rootURL: PreviewSchemeHandler.bundledRootURL, cache: failingCache)
        let webView = try await loadedPreview(configuration: makeConfiguration(handler: handler))

        _ = try await webView.evaluateJavaScript(
            PreviewWebView.updateScript(html: MarkdownRenderer.render("Inline $a^2$."), lineCount: 1)
        )
        _ = try await webView.callAsyncJavaScript("return await MarsDawn.whenIdle();", contentWorld: .page)

        let state = try await libraryState(in: webView)
        #expect(!state.hasKatex)
        #expect(state.pendingMath == 0)
        #expect(!state.katexLoading)
        let errorCount = try await webView.callAsyncJavaScript(
            "return document.querySelectorAll('#content .math-inline.math-done.math-error').length;",
            contentWorld: .page
        ) as? Int
        #expect(errorCount == 1)
    }

    private struct LibraryState: Decodable {
        let hasKatex: Bool
        let hasHljs: Bool
        let vendorScripts: Int
        let katexLinks: Int
        let katexOutputs: Int
        let pendingMath: Int
        let highlightedBlocks: Int
        let highlightSpans: Int
        let katexLoading: Bool
        let hljsLoading: Bool
    }

    private struct SyncUpdateState: Decodable {
        let katexOutputs: Int
        let pendingMath: Int
        let highlightedBlocks: Int
        let highlightSpans: Int
        let katexLoading: Bool
        let hljsLoading: Bool
        let annotation: String
    }

    private struct WhenIdleState: Decodable {
        let loadingBefore: Bool
        let katexBefore: Int
        let hljsBefore: Int
        let katexAfter: Int
        let hljsAfter: Int
        let highlightSpansAfter: Int
        let loadingAfter: Bool
        let pendingAfter: Int
    }
}
#endif
