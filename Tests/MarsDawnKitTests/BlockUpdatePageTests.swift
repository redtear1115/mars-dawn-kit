#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit
@testable import MarsDawnKit

/// End-to-end WebKit verification of `PreviewWebView.blockUpdateScript` and `MarsDawn.updateBlocks`.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct BlockUpdatePageTests {
    private func loadedPreview() async throws -> PreviewWKWebView {
        let webView = PreviewWKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 800),
                                       configuration: PreviewWebView.makeConfiguration())
        webView.applyContentRuleList(try await PreviewContentRules.ruleList(allowRemoteImages: false))
        #expect(webView.load(URLRequest(url: PreviewSchemeHandler.pageURL(theme: .dawn))) != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!webView.isLoading)
        return webView
    }

    @discardableResult
    private func pushBlocks(model: BlockModel, previous: BlockModel?, to webView: PreviewWKWebView) async throws -> Bool {
        let script = PreviewWebView.blockUpdateScript(model: model, previous: previous)
        let result = try await webView.evaluateJavaScript(script)
        return (result as? Bool) ?? false
    }

    private func pushFull(_ markdown: String, to webView: PreviewWKWebView) async throws {
        _ = try await webView.evaluateJavaScript(
            PreviewWebView.updateScript(html: MarkdownRenderer.render(markdown), lineCount: LineIndex(markdown).lineCount)
        )
    }

    private func settle(_ webView: PreviewWKWebView) async throws {
        _ = try? await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)
    }

    private func state(of webView: PreviewWKWebView) async throws -> (html: String, lines: [String], lang: String) {
        let html = try await webView.callAsyncJavaScript(
            "return document.getElementById('content').innerHTML;", contentWorld: .page
        ) as? String ?? "<unreadable>"
        let lines = try await webView.callAsyncJavaScript(
            "return [...document.querySelectorAll('#content [data-line]')].map((e) => e.tagName + ':' + e.getAttribute('data-line'));",
            contentWorld: .page
        ) as? [String] ?? []
        let lang = try await webView.callAsyncJavaScript(
            "return document.getElementById('content').getAttribute('lang') ?? '';", contentWorld: .page
        ) as? String ?? ""
        return (html, lines, lang)
    }

    /// Structural summary of `#content` that ignores Mermaid's per-page generated SVG element IDs.
    private func structure(of webView: PreviewWKWebView) async throws -> [String] {
        try await webView.callAsyncJavaScript("""
        return [...document.getElementById('content').children].map((el) => {
          const line = el.getAttribute('data-line') ?? '';
          const cls = el.className || '';
          if (el.classList.contains('mermaid-block')) {
            const svgCount = el.querySelectorAll('.mermaid-output svg').length;
            const err = el.getAttribute('data-error') ?? '';
            const docLine = el.querySelector('.mermaid-error')?.getAttribute('data-doc-line') ?? '';
            const src = el.querySelector('.mermaid-source')?.textContent ?? '';
            return `${el.tagName}|${cls}|${line}|svg=${svgCount}|err=${err}|docLine=${docLine}|src=${src}`;
          }
          return `${el.tagName}|${cls}|${line}|${el.innerHTML}`;
        });
        """, contentWorld: .page) as? [String] ?? []
    }

    private func freshState(_ markdown: String) async throws -> (html: String, lines: [String], lang: String) {
        let webView = try await loadedPreview()
        try await pushFull(markdown, to: webView)
        try await settle(webView)
        return try await state(of: webView)
    }

    private func freshStructure(_ markdown: String) async throws -> [String] {
        let webView = try await loadedPreview()
        try await pushFull(markdown, to: webView)
        try await settle(webView)
        return try await structure(of: webView)
    }

    private func expectMatchesFresh(
        _ webView: PreviewWKWebView,
        _ markdown: String,
        _ comment: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let actual = try await state(of: webView)
        let expected = try await freshState(markdown)
        #expect(actual.lang == expected.lang, "\(comment): lang", sourceLocation: sourceLocation)
        #expect(actual.lines == expected.lines, "\(comment): source line numbers", sourceLocation: sourceLocation)
        #expect(actual.html == expected.html, "\(comment): content innerHTML", sourceLocation: sourceLocation)
    }

    private func tagBlocks(_ webView: PreviewWKWebView) async throws {
        _ = try await webView.callAsyncJavaScript(
            "[...document.getElementById('content').children].forEach((el, i) => { el._blockProbe = i; }); return 0;",
            contentWorld: .page
        )
    }

    private func tags(_ webView: PreviewWKWebView) async throws -> [Int] {
        try await webView.callAsyncJavaScript(
            "return [...document.getElementById('content').children].map((el) => el._blockProbe ?? -1);",
            contentWorld: .page
        ) as? [Int] ?? []
    }

    @Test func patchSequenceMatchesFreshPageAcrossMarkdownFeatures() async throws {
        let versions = [
            """
            ---
            title: Doc
            ---
            # Title

            [TOC]

            Intro with math $x^2$ and note[^1].

            ```swift
            let a = 1
            ```

            | k | v |
            |---|---|
            | 1 | 2 |

            <details>
            <summary>Fold</summary>

            Inside **bold**.

            </details>

            ::::spoiler Outer

            :::info Inner
            Nested text
            :::

            ::::

            [^1]: First note.
            """,
            """
            ---
            title: Doc
            ---
            # Title

            Added lead paragraph.

            [TOC]

            Intro with math $x^2$ and note[^1].

            ```swift
            let a = 1
            ```

            ## Second Section

            | k | v |
            |---|---|
            | 1 | 2 |

            <details>
            <summary>Fold</summary>

            Inside **bold**.

            </details>

            ::::spoiler Outer

            :::info Inner
            Nested text
            :::

            ::::

            [^1]: First note.
            """,
            "---\r\ntitle: Doc\r\n---\r\n# Title\r\n\r\nAdded lead paragraph.\r\n\r\n[TOC]\r\n\r\n"
                + "<div class=\"raw\">ok</div>\r\n\r\n$$\r\n\\frac{1}{2}\r\n$$\r\n\r\n"
                + "```swift\r\nlet a = 1\r\n```\r\n\r\n"
                + "- item 1\r\n- item 2\r\n",
        ]

        let webView = try await loadedPreview()
        var previous: BlockModel?
        for (index, markdown) in versions.enumerated() {
            let current = BlockModel(markdown: markdown, previous: previous)
            #expect(current.fullUpdateReason == nil, "step \(index)")
            let applied = try await pushBlocks(model: current, previous: previous, to: webView)
            #expect(applied, "step \(index) applied")
            previous = current
        }
        try await settle(webView)
        if let final = versions.last {
            try await expectMatchesFresh(webView, final, "feature sequence")
        }
    }

    /// `#content` without the Mermaid SVGs, whose ids differ from page to page.
    private func contentWithoutDiagrams(_ webView: PreviewWKWebView) async throws -> String {
        try await webView.callAsyncJavaScript("""
        const copy = document.getElementById('content').cloneNode(true);
        copy.querySelectorAll('.mermaid-output').forEach((el) => el.replaceChildren());
        return copy.innerHTML;
        """, contentWorld: .page) as? String ?? "<unreadable>"
    }

    /// The golden corpus through one long-lived page, each document patched over the one before and
    /// then shifted down, must read as the whole-document update does.
    @Test func goldenCorpusPatchesReadAsWholeDocumentUpdates() async throws {
        let patched = try await loadedPreview()
        let reference = try await loadedPreview()
        var previous: BlockModel?
        var blockPatched = 0
        for name in HTMLGoldenCorpus.names() {
            let input = try HTMLGoldenCorpus.input(name)
            let options = try HTMLGoldenCorpus.options(for: name)
            for (step, markdown) in [input, "Lead paragraph.\n\n" + input].enumerated() {
                let model = BlockModel(markdown: markdown, options: options, previous: previous)
                if model.fullUpdateReason == nil { blockPatched += 1 }
                #expect(try await pushBlocks(model: model, previous: previous, to: patched), "\(name) step \(step)")
                previous = model
                try await settle(patched)

                _ = try await reference.evaluateJavaScript(PreviewWebView.updateScript(html: ""))
                _ = try await reference.evaluateJavaScript(PreviewWebView.updateScript(
                    html: MarkdownRenderer.render(markdown, options: options), lineCount: LineIndex(markdown).lineCount))
                try await settle(reference)

                let actual = try await contentWithoutDiagrams(patched)
                let expected = try await contentWithoutDiagrams(reference)
                #expect(actual == expected, "\(name) step \(step)")
            }
        }
        // Most of the corpus must go through block patches, or this compares update() with itself.
        #expect(blockPatched > HTMLGoldenCorpus.names().count)
        print("block-patched \(blockPatched) of \(HTMLGoldenCorpus.names().count * 2) corpus steps")
    }

    @Test func foldControlsAndRawLineAttributesSurvivePatches() async throws {
        let code = "```text\n" + (1...30).map { "line \($0)\n" }.joined() + "```\n"
        let v1Text = "## Head\n\n\(code)\n<div data-line=\"99\">raw</div>\n\nTail.\n"
        let v2Text = "New.\n\n" + v1Text

        let webView = try await loadedPreview()
        let m1 = BlockModel(markdown: v1Text)
        #expect(try await pushBlocks(model: m1, previous: nil, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, v1Text, "first patch")

        let m2 = BlockModel(markdown: v2Text, previous: m1)
        #expect(try await pushBlocks(model: m2, previous: m1, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, v2Text, "shifted")

        // A folded code block stays folded when the host starts over without a base.
        _ = try await webView.callAsyncJavaScript(
            "document.querySelector('#content .md-fold-block').click(); return 0;", contentWorld: .page
        )
        #expect(try await pushBlocks(model: BlockModel(markdown: v1Text, previous: m2), previous: nil, to: webView))
        try await settle(webView)
        let folded = try await webView.callAsyncJavaScript(
            "return document.querySelectorAll('#content .md-block-collapsed').length;", contentWorld: .page
        ) as? Int
        #expect(folded == 1)
    }

    @Test func unchangedBlocksKeepExactDOMElementsAcrossEditsAndShifts() async throws {
        let v1Text = "# Title\n\nKept para.\n\n```swift\nlet x = 1\n```\n\nEdited para.\n\n$$\nx^2\n$$\n\n- a\n- b\n"
        let webView = try await loadedPreview()
        let m1 = BlockModel(markdown: v1Text)
        #expect(try await pushBlocks(model: m1, previous: nil, to: webView))
        try await settle(webView)
        try await tagBlocks(webView)

        // Edit one paragraph in place and prepend a new block to shift all lines below.
        let v2Text = "Prepended.\n\n" + v1Text.replacingOccurrences(of: "Edited para.", with: "Edited para, changed.")
        let m2 = BlockModel(markdown: v2Text, previous: m1)
        #expect(try await pushBlocks(model: m2, previous: m1, to: webView))
        try await settle(webView)

        #expect(try await tags(webView) == [-1, 0, 1, 2, -1, 4, 5])
        try await expectMatchesFresh(webView, v2Text, "shifted and edited")

        // Reorder blocks: still the same DOM nodes.
        try await tagBlocks(webView)
        let v3Text = "- a\n- b\n\nPrepended.\n\n# Title\n\nKept para.\n\n```swift\nlet x = 1\n```\n\nEdited para, changed.\n\n$$\nx^2\n$$\n"
        let m3 = BlockModel(markdown: v3Text, previous: m2)
        #expect(try await pushBlocks(model: m3, previous: m2, to: webView))
        try await settle(webView)

        #expect(try await tags(webView) == [6, 0, 1, 2, 3, 4, 5])
        try await expectMatchesFresh(webView, v3Text, "reordered")
    }

    @Test func mermaidBlocksPreserveNodesAndRemapErrorsOnShift() async throws {
        let valid = "flowchart LR\n  A[NodeA] --> B[NodeB]\n"
        let broken = "flowchart LR\n  not valid (((\n"
        let v1Text = "Lead.\n\n```mermaid\n\(valid)```\n\n```mermaid\n\(broken)```\n"
        let v2Text = "New line.\n\n" + v1Text

        let webView = try await loadedPreview()
        let m1 = BlockModel(markdown: v1Text)
        #expect(try await pushBlocks(model: m1, previous: nil, to: webView))
        try await settle(webView)
        try await tagBlocks(webView)

        let m2 = BlockModel(markdown: v2Text, previous: m1)
        #expect(try await pushBlocks(model: m2, previous: m1, to: webView))
        try await settle(webView)

        #expect(try await tags(webView) == [-1, 0, 1, 2])
        let actual = try await structure(of: webView)
        let expected = try await freshStructure(v2Text)
        #expect(actual == expected)
    }

    @Test func wrongBaseRevisionReturnsFalseAndChangesNothing() async throws {
        let webView = try await loadedPreview()
        let m1 = BlockModel(markdown: "# First\n\nBody.\n")
        #expect(try await pushBlocks(model: m1, previous: nil, to: webView))
        try await settle(webView)
        try await tagBlocks(webView)
        let before = try await state(of: webView)

        // Build a patch against a different base revision than what the page holds.
        let bogusBase = BlockModel(markdown: "# Other\n\nDifferent.\n")
        let m2 = BlockModel(markdown: "# Second\n\nUpdated.\n", previous: bogusBase)
        let rejected = try await pushBlocks(model: m2, previous: bogusBase, to: webView)
        #expect(!rejected)

        let afterReject = try await state(of: webView)
        #expect(afterReject.html == before.html)
        #expect(afterReject.lines == before.lines)
        #expect(afterReject.lang == before.lang)
        #expect(try await tags(webView) == [0, 1])

        // Retrying with previous: nil succeeds and updates the page.
        #expect(try await pushBlocks(model: m2, previous: nil, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, "# Second\n\nUpdated.\n", "recovered after wrong base")
    }

    @Test func mixingUpdateAndUpdateBlocksWorksBothWays() async throws {
        let webView = try await loadedPreview()
        let v1Text = "# Title\n\nKeep me.\n\nChange me.\n"
        let v2Text = "# Title\n\nKeep me.\n\nChanged via full update.\n"
        let v3Text = "# Title\n\nKeep me.\n\nChanged via block update.\n"
        let v4Text = "Added.\n\n" + v3Text

        // 1. Start with updateBlocks, then switch to full update(): unchanged blocks are still reused.
        let m1 = BlockModel(markdown: v1Text)
        #expect(try await pushBlocks(model: m1, previous: nil, to: webView))
        try await settle(webView)
        try await tagBlocks(webView)

        try await pushFull(v2Text, to: webView)
        try await settle(webView)
        #expect(try await tags(webView) == [0, 1, -1])
        try await expectMatchesFresh(webView, v2Text, "updateBlocks -> update")

        // 2. After full update(), blockState is null, so an incremental patch with non-nil base returns false.
        let m3FromM1 = BlockModel(markdown: v3Text, previous: m1)
        #expect(try await pushBlocks(model: m3FromM1, previous: m1, to: webView) == false)

        // Replacing with previous: nil succeeds and reuses the unchanged blocks on the page, and
        // subsequent incremental patches reuse its nodes.
        try await tagBlocks(webView)
        #expect(try await pushBlocks(model: m3FromM1, previous: nil, to: webView))
        try await settle(webView)
        #expect(try await tags(webView) == [0, 1, -1])
        try await expectMatchesFresh(webView, v3Text, "update -> updateBlocks(nil)")

        try await tagBlocks(webView)
        let m4 = BlockModel(markdown: v4Text, previous: m3FromM1)
        #expect(try await pushBlocks(model: m4, previous: m3FromM1, to: webView))
        try await settle(webView)
        #expect(try await tags(webView) == [-1, 0, 1, 2])
        try await expectMatchesFresh(webView, v4Text, "incremental after recovery")

        // 3. Full-update fallback (unbalanced raw HTML and U+0000) through blockUpdateScript.
        let unbalancedText = "<div>\n\nMiddle.\n\n</div>\n"
        let unbalanced = BlockModel(markdown: unbalancedText, previous: m4)
        #expect(unbalanced.fullUpdateReason == .unbalancedRawHTML)
        #expect(try await pushBlocks(model: unbalanced, previous: m4, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, unbalancedText, "unbalanced raw HTML fallback")

        let reservedText = "---\ntitle: a\u{0}b\n---\nBody.\n"
        let reserved = BlockModel(markdown: reservedText, previous: unbalanced)
        #expect(reserved.fullUpdateReason == .reservedCharacter)
        #expect(try await pushBlocks(model: reserved, previous: unbalanced, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, reservedText, "reserved character fallback")

        // 4. Returning to normal block mode after a fullUpdateReason model works directly.
        let backText = "# Back\n\nNormal again.\n"
        let back = BlockModel(markdown: backText, previous: reserved)
        #expect(back.fullUpdateReason == nil)
        #expect(try await pushBlocks(model: back, previous: reserved, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, backText, "back to block mode")
    }

    @Test func contentLanguageUpdatesAndClearsAcrossBlockPatches() async throws {
        let webView = try await loadedPreview()
        let jaText = "# 見出し\n\nこれは日本語の文章です。\n"
        let enText = "# Heading\n\nThis is English text.\n"

        let m1 = BlockModel(markdown: jaText)
        #expect(m1.language == "ja")
        #expect(try await pushBlocks(model: m1, previous: nil, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, jaText, "japanese lang set")

        let m2 = BlockModel(markdown: enText, previous: m1)
        #expect(m2.language == nil)
        #expect(try await pushBlocks(model: m2, previous: m1, to: webView))
        try await settle(webView)
        try await expectMatchesFresh(webView, enText, "lang cleared")
    }

    @Test func rawHTMLReproInputsFallBackAndMatchFreshPage() async throws {
        let inputs = [
            "<noscript><div></noscript>\n\nAfter.\n",
            "x <form><table><form></form></table></form> y\n\n## After\n",
            "<svg><font color=\"red\"></font><style/></svg>\n\nAfter.\n",
            "<svg><title><style><!--</style><div>--></style></title></svg>\n\nAfter.\n",
            "<div><svg><font color=\"red\"></font><a/></svg></div>\n\nAfter.\n",
        ]
        let webView = try await loadedPreview()
        var previous: BlockModel?
        for (index, markdown) in inputs.enumerated() {
            let model = BlockModel(markdown: markdown, previous: previous)
            #expect(model.fullUpdateReason == .unbalancedRawHTML, "repro \(index) must take full update")
            #expect(try await pushBlocks(model: model, previous: previous, to: webView), "repro \(index) applied")
            try await settle(webView)
            try await expectMatchesFresh(webView, markdown, "repro \(index)")
            previous = model
        }
    }

    private func expectMatchesFreshIgnoringDetailsOpen(
        _ webView: PreviewWKWebView,
        _ markdown: String,
        _ comment: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let actual = try await state(of: webView)
        let expected = try await freshState(markdown)
        #expect(actual.lang == expected.lang, "\(comment): lang", sourceLocation: sourceLocation)
        #expect(actual.lines == expected.lines, "\(comment): source line numbers", sourceLocation: sourceLocation)
        let normalizedActual = try await webView.callAsyncJavaScript("""
        const copy = document.getElementById('content').cloneNode(true);
        copy.querySelectorAll('details').forEach((d) => d.removeAttribute('open'));
        return copy.innerHTML;
        """, contentWorld: .page) as? String ?? "<unreadable>"
        #expect(normalizedActual == expected.html, "\(comment): content innerHTML (ignoring open)", sourceLocation: sourceLocation)
    }

    private func verifyOpenDetailsPreservedAcrossRelativeLineEdit(
        v1: String,
        v2: String,
        label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let webView = try await loadedPreview()
        let m1 = BlockModel(markdown: v1)
        #expect(m1.fullUpdateReason == nil, "\(label): v1 block mode", sourceLocation: sourceLocation)
        #expect(try await pushBlocks(model: m1, previous: nil, to: webView), "\(label): v1 applied", sourceLocation: sourceLocation)
        try await settle(webView)
        try await tagBlocks(webView)

        let opened = try await webView.callAsyncJavaScript("""
        const details = document.querySelector('#content details');
        if (!details) return false;
        details.open = true;
        details._detailsProbe = 42;
        return details.open;
        """, contentWorld: .page) as? Bool
        #expect(opened == true, "\(label): details opened", sourceLocation: sourceLocation)

        let m2 = BlockModel(markdown: v2, previous: m1)
        #expect(m2.fullUpdateReason == nil, "\(label): v2 block mode", sourceLocation: sourceLocation)
        #expect(m2.blocks.first?.contentHash != m1.blocks.first?.contentHash, "\(label): template hash differs", sourceLocation: sourceLocation)
        #expect(try await pushBlocks(model: m2, previous: m1, to: webView), "\(label): v2 applied", sourceLocation: sourceLocation)
        try await settle(webView)

        let afterV2 = try await webView.callAsyncJavaScript("""
        const details = document.querySelector('#content details');
        return [details?.open ? 1 : 0, details?._detailsProbe ?? -1];
        """, contentWorld: .page) as? [Int]
        #expect(afterV2 == [1, 42], "\(label): still open and same details DOM node after blank line", sourceLocation: sourceLocation)
        #expect(try await tags(webView) == [0], "\(label): same top-level block node", sourceLocation: sourceLocation)
        try await expectMatchesFreshIgnoringDetailsOpen(webView, v2, "\(label) after blank line", sourceLocation: sourceLocation)

        let v3 = "Prepended.\n\n" + v2
        let m3 = BlockModel(markdown: v3, previous: m2)
        #expect(try await pushBlocks(model: m3, previous: m2, to: webView), "\(label): v3 applied", sourceLocation: sourceLocation)
        try await settle(webView)

        let afterV3 = try await webView.callAsyncJavaScript("""
        const details = document.querySelector('#content details');
        return [details?.open ? 1 : 0, details?._detailsProbe ?? -1];
        """, contentWorld: .page) as? [Int]
        #expect(afterV3 == [1, 42], "\(label): still open and same details DOM node after prepend", sourceLocation: sourceLocation)
        #expect(try await tags(webView) == [-1, 0], "\(label): top-level block node kept on shift", sourceLocation: sourceLocation)
        try await expectMatchesFreshIgnoringDetailsOpen(webView, v3, "\(label) after prepend", sourceLocation: sourceLocation)
    }

    @Test func detailsStaysOpenWhenOnlyRelativeLineNumbersChange() async throws {
        let v1 = "<details>\n<summary>S</summary>\n\nA\n\nB\n\n</details>\n"
        let v2 = "<details>\n<summary>S</summary>\n\nA\n\n\nB\n\n</details>\n"
        try await verifyOpenDetailsPreservedAcrossRelativeLineEdit(v1: v1, v2: v2, label: "details")
    }

    @Test func foldedCalloutStaysOpenWhenOnlyRelativeLineNumbersChange() async throws {
        let v1 = "> [!NOTE]-\n> A\n>\n> B\n"
        let v2 = "> [!NOTE]-\n> A\n>\n>\n> B\n"
        try await verifyOpenDetailsPreservedAcrossRelativeLineEdit(v1: v1, v2: v2, label: "callout")
    }
}
#endif
