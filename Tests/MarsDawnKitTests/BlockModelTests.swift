import Foundation
import Testing
@testable import MarsDawnKit

@Suite("BlockModel")
struct BlockModelTests {
    @Test("Every html-golden fixture matches MarkdownRenderer.render byte for byte", arguments: HTMLGoldenCorpus.names())
    func htmlGoldenFixturesMatchRenderer(_ name: String) throws {
        let markdown = try HTMLGoldenCorpus.input(name)
        let options = try HTMLGoldenCorpus.options(for: name)
        let expected = MarkdownRenderer.renderResult(markdown, options: options)
        let model = BlockModel(markdown: markdown, options: options)
        #expect(Array(model.html.utf8) == Array(expected.html.utf8), "fixture \(name)")
        #expect(model.fallback == expected.fallback, "fixture \(name)")
        #expect(model.lineCount == LineIndex(markdown).lineCount, "fixture \(name)")
    }

    @Test("Every RenderGoldenCorpus document matches MarkdownRenderer.render byte for byte", arguments: RenderGoldenCorpus.documents)
    func renderGoldenCorpusMatchesRenderer(_ markdown: String) {
        let expected = MarkdownRenderer.renderResult(markdown)
        let model = BlockModel(markdown: markdown)
        #expect(Array(model.html.utf8) == Array(expected.html.utf8))
        #expect(model.fallback == expected.fallback)
    }

    static let extraCases: [(name: String, markdown: String)] = [
        ("headings and TOC", "# Title\n\n[TOC]\n\n## Section A\n\nBody.\n\n### Sub\n\nMore.\n"),
        ("footnotes across blocks", "First[^1].\n\nSecond[^2] and again[^1].\n\n[^1]: Note one.\n\n[^2]: Note two.\n\n[^unused]: Extra.\n"),
        ("math", "Inline $a + b$ and $$c^2$$.\n\n$$\n\\frac{1}{2}\n$$\n\n```math\nx^3\n```\n"),
        ("mermaid", "Before.\n\n```mermaid\nflowchart LR\n  A --> B\n```\n\nAfter.\n"),
        ("code fences", "```swift\nlet x = 1\n```\n\n```js=101\nconst y = 2\n```\n\n```\nplain\n```\n"),
        ("table", "| Left | Center | Right |\n|:-----|:------:|------:|\n| 1 | 2 | 3 |\n| 4 | 5 | 6 |\n"),
        ("details group", "<details>\n<summary>More</summary>\n\nInside **bold**.\n\n- a\n- b\n\n</details>\n\nOutside.\n"),
        ("nested containers", "::::spoiler Outer\n\n:::info Inner\nHello\n:::\n\n::::\n\nAfter.\n"),
        ("container inside details", "<details>\n<summary>Wrap</summary>\n\n:::warning Note\nWatch out\n:::\n\n</details>\n\nTail.\n"),
        ("split paragraph around container", "Before\n:::info\nInside\n:::\nAfter\n"),
        ("front matter pairs", "---\ntitle: Hello\nauthor: Ray\n---\n# Heading\n\nBody.\n"),
        ("front matter japanese", "---\nlang: ja\ntitle: テスト\n---\n# 見出し\n\n本文です。\n"),
        ("crlf", "---\r\ntitle: Win\r\n---\r\n# Heading\r\n\r\nLine 1\r\nLine 2\r\n\r\n- a\r\n- b\r\n"),
        ("balanced raw html", "<div class=\"box\">\n<p>Raw</p>\n</div>\n\n<svg><path d=\"M0 0\"/></svg>\n\nAfter.\n"),
        ("unbalanced raw html", "<div>\n\nMiddle paragraph.\n\n</div>\n"),
        ("alerts and quotes", "> Plain quote.\n\n> [!NOTE]\n> Alert text.\n\n> [!tip]+ Foldable\n> Hidden body.\n"),
    ]

    @Test("Extra document cases match MarkdownRenderer.render byte for byte")
    func extraCasesMatchRendererByteForByte() {
        for (name, markdown) in Self.extraCases {
            let expected = MarkdownRenderer.render(markdown)
            let model = BlockModel(markdown: markdown)
            #expect(Array(model.html.utf8) == Array(expected.utf8), "\(name)")
        }
    }

    @Test("Block kinds reflect top-level unit types")
    func blockKindsCoverTopLevelUnits() {
        let markdown = """
        ---
        title: Kinds
        ---
        # Heading

        [TOC]

        Paragraph with note[^1].

        ```swift
        let x = 1
        ```

        ```mermaid
        flowchart LR
          A --> B
        ```

        $$
        x^2
        $$

        | a | b |
        |---|---|
        | 1 | 2 |

        - item

        > quote

        > [!NOTE]
        > alert

        :::info
        container
        :::

        <div>ok</div>

        ---

        [^1]: footnote body
        """
        let model = BlockModel(markdown: markdown)
        #expect(model.fullUpdateReason == nil)
        #expect(model.blocks.map(\.kind) == [
            .frontMatter,
            .heading,
            .tableOfContents,
            .paragraph,
            .codeBlock,
            .mermaid,
            .math,
            .table,
            .list,
            .blockQuote,
            .callout,
            .callout,
            .html,
            .thematicBreak,
            .footnotes,
        ])
        #expect(model.blocks.first?.startLine == 1)
        #expect(model.blocks.last?.startLine == nil)
    }

    @Test("Inserting a line and blank line above preserves IDs and hashes while shifting startLine")
    func insertingAboveShiftsLinesWithoutChangingIDsOrHashes() {
        let baseMarkdown = """
        # Title

        First paragraph[^1].

        - one
        - two

        ```swift
        let a = 1
        ```

        [^1]: Footnote.
        """
        let base = BlockModel(markdown: baseMarkdown)
        let shifted = BlockModel(markdown: "Prepended.\n\n" + baseMarkdown, previous: base)

        #expect(shifted.blocks.count == base.blocks.count + 1)
        #expect(!base.blocks.map(\.id).contains(shifted.blocks[0].id))
        #expect(shifted.blocks[0].startLine == 1)

        for index in base.blocks.indices {
            let old = base.blocks[index]
            let current = shifted.blocks[index + 1]
            #expect(current.id == old.id, "block \(index) keeps its id")
            #expect(current.contentHash == old.contentHash, "block \(index) keeps its hash")
            #expect(current.kind == old.kind)
            if let oldLine = old.startLine {
                #expect(current.startLine == oldLine + 2, "block \(index) shifted by 2 lines")
            } else {
                #expect(current.startLine == nil, "footnote block stays unlined")
            }
        }
    }

    @Test("Editing one paragraph keeps its ID, changes its hash, and never reuses retired IDs")
    func editingOneParagraphKeepsIDAndChangesHash() {
        let v1 = BlockModel(markdown: "# Title\n\nAlpha.\n\nBeta.\n")
        #expect(v1.blocks.map(\.id) == [1, 2, 3])

        let v2 = BlockModel(markdown: "# Title\n\nAlpha edited.\n\nBeta.\n", previous: v1)
        #expect(v2.blocks.map(\.id) == [1, 2, 3])
        #expect(v2.blocks[0].contentHash == v1.blocks[0].contentHash)
        #expect(v2.blocks[1].contentHash != v1.blocks[1].contentHash)
        #expect(v2.blocks[2].contentHash == v1.blocks[2].contentHash)

        // Editing the first block in place also keeps its ID when the kind matches.
        let v3 = BlockModel(markdown: "# Retitled\n\nAlpha edited.\n\nBeta.\n", previous: v2)
        #expect(v3.blocks.map(\.id) == [1, 2, 3])
        #expect(v3.blocks[0].contentHash != v2.blocks[0].contentHash)

        // Changing kind retires ID 2 and allocates a new ID (4).
        let v4 = BlockModel(markdown: "# Retitled\n\n## Now Heading\n\nBeta.\n", previous: v3)
        #expect(v4.blocks.map(\.id) == [1, 4, 3])

        // Inserting a brand-new paragraph later must not reuse retired ID 2.
        let v5 = BlockModel(markdown: "# Retitled\n\n## Now Heading\n\nFresh.\n\nBeta.\n", previous: v4)
        #expect(v5.blocks.map(\.id) == [1, 4, 5, 3])
    }

    @Test("Patch operations cover unchanged, insert, delete, and move")
    func patchOperationsCoverInsertDeleteMoveAndUnchanged() {
        let base = BlockModel(markdown: "A\n\nB\n\nC\n\nD\n")

        // Unchanged: one merged keep run.
        let same = BlockModel(markdown: "A\n\nB\n\nC\n\nD\n", previous: base)
        let samePatch = same.patch(from: base)
        #expect(samePatch.baseRevision == base.revision)
        #expect(samePatch.revision == same.revision)
        #expect(samePatch.operations == [.keep(from: 0, count: 4, lineDelta: 0)])

        // Insert at top: insert + one shifted keep run for all 4 following blocks.
        let inserted = BlockModel(markdown: "Top\n\nA\n\nB\n\nC\n\nD\n", previous: base)
        let insertPatch = inserted.patch(from: base)
        #expect(insertPatch.operations == [
            .insert(inserted.blocks[0]),
            .keep(from: 0, count: 4, lineDelta: 2),
        ])

        // Delete middle block B: two keep runs with different lineDelta.
        let deleted = BlockModel(markdown: "A\n\nC\n\nD\n", previous: base)
        let deletePatch = deleted.patch(from: base)
        #expect(deletePatch.operations == [
            .keep(from: 0, count: 1, lineDelta: 0),
            .keep(from: 2, count: 2, lineDelta: -2),
        ])

        // Move D to front: two keep runs, zero inserts.
        let moved = BlockModel(markdown: "D\n\nA\n\nB\n\nC\n", previous: base)
        let movePatch = moved.patch(from: base)
        #expect(movePatch.operations == [
            .keep(from: 3, count: 1, lineDelta: -6),
            .keep(from: 0, count: 3, lineDelta: 2),
        ])

        // Nil previous produces baseRevision == nil and all inserts.
        let freshPatch = base.patch(from: nil)
        #expect(freshPatch.baseRevision == nil)
        #expect(freshPatch.operations == base.blocks.map { .insert($0) })
    }

    @Test("Fallbacks and fullUpdateReason cases behave as designed")
    func fallbacksAndFullUpdateReasons() {
        // tooComplex
        let complexSource = "# Heading\n\nParagraph one.\n\nParagraph two.\n"
        let complexOptions = MarkdownRenderer.Options(maxNodes: 2)
        let complex = BlockModel(markdown: complexSource, options: complexOptions)
        #expect(complex.fallback == .tooComplex)
        #expect(complex.fullUpdateReason == nil)
        #expect(complex.blocks.count == 1)
        #expect(complex.blocks[0].kind == .sourceFallback)
        #expect(complex.blocks[0].startLine == 1)
        #expect(Array(complex.html.utf8) == Array(MarkdownRenderer.render(complexSource, options: complexOptions).utf8))

        // tooLarge (including Japanese text: language must stay nil to match MarkdownRenderer)
        let largeSource = "これは日本語のとても長い文章です。\n"
        let largeOptions = MarkdownRenderer.Options(maxBytes: 10)
        let large = BlockModel(markdown: largeSource, options: largeOptions)
        #expect(large.fallback == .tooLarge)
        #expect(large.language == nil)
        #expect(large.fullUpdateReason == nil)
        #expect(large.blocks.count == 1)
        #expect(large.blocks[0].kind == .sourceFallback)
        #expect(large.blocks[0].startLine == 1)
        #expect(Array(large.html.utf8) == Array(MarkdownRenderer.render(largeSource, options: largeOptions).utf8))

        // unbalanced <div> across blocks: blocks still listed, fullUpdateReason == .unbalancedRawHTML
        let unbalancedSource = "<div>\n\nMiddle.\n\n</div>\n"
        let unbalanced = BlockModel(markdown: unbalancedSource)
        #expect(unbalanced.fullUpdateReason == .unbalancedRawHTML)
        #expect(unbalanced.blocks.count == 3)
        #expect(Array(unbalanced.html.utf8) == Array(MarkdownRenderer.render(unbalancedSource).utf8))

        // Patching from a model with fullUpdateReason != nil sets baseRevision to nil.
        let clean = BlockModel(markdown: "Clean.\n", previous: unbalanced)
        let patchAfterUnbalanced = clean.patch(from: unbalanced)
        #expect(patchAfterUnbalanced.baseRevision == nil)
        #expect(patchAfterUnbalanced.operations == clean.blocks.map { .insert($0) })

        // U+0000 in the source: blocks empty, the whole-document update.
        let nulSource = "---\ntitle: a\u{0}line=\"3\"\n---\nBody.\n"
        let reserved = BlockModel(markdown: nulSource)
        #expect(reserved.fullUpdateReason == .reservedCharacter)
        #expect(reserved.blocks.isEmpty)
        #expect(Array(reserved.html.utf8) == Array(MarkdownRenderer.render(nulSource).utf8))
    }

    @Test("Text that looks like a line attribute or placeholder is left alone")
    func documentTextIsNeverTakenForALinePlaceholder() {
        // Character references decode to text; a NUL reference becomes U+FFFD, never U+0000.
        let source = "Lead.\n\ndata-md&#45;line=\"3\" and data\\-line=\"4\" and &#0;line=\"5\"\n\n"
            + "<div data-line=\"99\" data-md-line=\"7\">raw</div>\n\n`data-line=\"1\"`\n"
        let model = BlockModel(markdown: source)
        #expect(model.fullUpdateReason == nil)
        #expect(Array(model.html.utf8) == Array(MarkdownRenderer.render(source).utf8))
        let shifted = BlockModel(markdown: "Top.\n\n" + source, previous: model)
        #expect(Array(shifted.html.utf8) == Array(MarkdownRenderer.render("Top.\n\n" + source).utf8))
        #expect(shifted.blocks.dropFirst().map(\.contentHash) == model.blocks.map(\.contentHash))
    }

    @Test("A block's html carries the document's line numbers")
    func blockHTMLHasAbsoluteLines() {
        let model = BlockModel(markdown: "A\n\n- one\n- two\n")
        #expect(model.blocks.map(\.html) == [
            "<p data-line=\"1\">A</p>\n",
            "<ul data-line=\"3\">\n<li data-line=\"3\">one\n</li>\n<li data-line=\"4\">two\n</li>\n</ul>\n",
        ])
    }

    @Test("Async make and DocumentSnapshot with previousBlocks work and honor cancellation")
    func asyncMakeAndDocumentSnapshotIntegration() async throws {
        let v1Source = "# Heading\n\nBody text.\n"
        let v2Source = "# Heading\n\nBody text edited.\n"

        let sync = BlockModel(markdown: v1Source)
        let asyncModel = try #require(await BlockModel.make(markdown: v1Source))
        #expect(asyncModel == sync)

        let cancelledModel = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await BlockModel.make(markdown: v1Source)
        }
        #expect(await cancelledModel.value == nil)

        // Existing DocumentSnapshot init leaves blockModel nil.
        let plainSnapshot = DocumentSnapshot(markdown: v1Source)
        #expect(plainSnapshot.blockModel == nil)

        // Block-enabled DocumentSnapshot renders once and carries IDs forward.
        let snap1 = DocumentSnapshot(markdown: v1Source, previousBlocks: nil)
        let model1 = try #require(snap1.blockModel)
        #expect(snap1.renderResult.html == model1.html)
        #expect(snap1.renderResult.fallback == model1.fallback)
        #expect(snap1.parseCounts == plainSnapshot.parseCounts)

        let snap2 = try #require(await DocumentSnapshot.make(markdown: v2Source, previousBlocks: model1))
        let model2 = try #require(snap2.blockModel)
        #expect(model2.blocks.map(\.id) == model1.blocks.map(\.id))
        #expect(snap2.renderResult.html == MarkdownRenderer.render(v2Source))

        let cancelledSnapshot = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await DocumentSnapshot.make(markdown: v2Source, previousBlocks: model1)
        }
        #expect(await cancelledSnapshot.value == nil)
    }
}
