import Foundation
import Testing
@testable import MarsDawnKit

struct DocumentSnapshotTests {
    private static let plain = "# Heading\n\nSome text.\n"
    private static let math = "# Heading\n\nSome math $x$.\n"
    private static let footnote = "Some text[^a].\n\n[^a]: A note.\n"
    private static let mathAndFootnote = "Some math $x$[^a].\n\n[^a]: A note.\n"
    private static let tenFootnotes = (1...10).map { "Text[^\($0)]." }.joined(separator: " ") + "\n\n"
        + (1...10).map { "[^\($0)]: Note \($0).\n" }.joined()

    static let corpus = RenderGoldenCorpus.documents + [
        "",
        plain,
        "> # Quoted\n\n- ## Listed\n\nSetext\n======\n",
        "# 日本語と中文\n\n日本語の文章です。這是中文。\n",
        "---\ntitle: Snapshot\n---\n# Body\n\nText.\n",
        "Inline $x$ and \\(y\\).\n\n$$\nx + y\n$$\n",
        "# Heading with $x^2$\n",
        "Only `$x$` here.\n\n```text\n$y$\n```\n",
        "$[^1]$\n\n[^1]: A note.\n",
        footnote + "\n[^unused]: Unreferenced note.\n",
        mathAndFootnote,
        tenFootnotes,
        "Text[^a] and more text[^b].\n\n[^a]: Same note.\n[^b]: Same note.\n",
        "Text[^a].\n\n[^a]: A note with $x$.\n",
        "::: tip $x$\n\nBody with $y$.\n\n:::\n",
        "::: tip title[^a]\n\nBody.\n\n:::\n\n[^a]: A note.\n",
        #"==mark== and \==escaped== and ==a\*b==."#,
        "| a | $b$ |\n|---|---|\n| c | d |\n",
        NestingShape.blockQuotes.source(ParseLimits.depthCeiling),
    ]

    @Test(arguments: corpus)
    func matchesIndependentAPIs(_ markdown: String) {
        expectMatchesIndependentAPIs(markdown)
    }

    @Test func matchesIndependentAPIsWithCustomLimits() {
        expectMatchesIndependentAPIs(Self.math, options: .init(maxNodes: 2), fallback: .tooComplex)
        expectMatchesIndependentAPIs("---\ntitle: Example\n---\n" + Self.math, options: .init(maxBytes: 12), fallback: .tooLarge)
    }

    private func expectMatchesIndependentAPIs(
        _ markdown: String,
        options: MarkdownRenderer.Options = .init(),
        fallback: MarkdownRenderer.FallbackReason? = nil
    ) {
        let (_, body, offset) = FrontMatter.split(markdown)
        let markdownBody = String(body)
        let snapshot = DocumentSnapshot(markdown: markdown, options: options)
        let rendered = MarkdownRenderer.renderResult(markdown, options: options)
        #expect(snapshot.renderResult.html.utf8.elementsEqual(rendered.html.utf8))
        #expect(snapshot.renderResult.fallback == rendered.fallback)
        if let fallback { #expect(snapshot.renderResult.fallback == fallback) }
        #expect(snapshot.statistics == TextStatistics(markdownBody: markdownBody))
        let outline = DocumentOutline(markdownBody: markdownBody, lineOffset: offset)
        #expect(snapshot.outline == outline)
        #expect(snapshot.outline.headings.map { Array($0.title.utf8) } == outline.headings.map { Array($0.title.utf8) })
        expectSameMath(snapshot.math, MathExtractor.extract(from: markdownBody))
    }

    private func expectSameMath(_ actual: MathExtractor.Extraction, _ expected: MathExtractor.Extraction) {
        #expect(actual.expressions == expected.expressions)
        #expect(actual.expressions.map { Array($0.tex.utf8) } == expected.expressions.map { Array($0.tex.utf8) })
        // A nonce appears inside every generated placeholder, including display-fence info strings.
        let actualSource = actual.markdown.replacingOccurrences(of: ":" + actual.nonce + "\u{E001}", with: ":nonce\u{E001}")
        let expectedSource = expected.markdown.replacingOccurrences(of: ":" + expected.nonce + "\u{E001}", with: ":nonce\u{E001}")
        #expect(actualSource.utf8.elementsEqual(expectedSource.utf8))
    }

    @Test func parsePassCounts() {
        let fixtures: [(String, String, ParseSession.Counts, ParseSession.Counts)] = [
            ("Plain", Self.plain, .init(preScans: 3, documentBuilds: 3), .init(preScans: 1, documentBuilds: 1)),
            ("Math", Self.math, .init(preScans: 5, documentBuilds: 5), .init(preScans: 2, documentBuilds: 2)),
            ("Footnote", Self.footnote, .init(preScans: 5, documentBuilds: 5, footnoteScans: 2),
             .init(preScans: 4, documentBuilds: 4, footnoteScans: 1)),
            ("Math + footnote", Self.mathAndFootnote, .init(preScans: 7, documentBuilds: 7, footnoteScans: 2),
             .init(preScans: 5, documentBuilds: 5, footnoteScans: 2)),
            ("Ten footnotes", Self.tenFootnotes, .init(preScans: 23, documentBuilds: 23, footnoteScans: 2),
             .init(preScans: 13, documentBuilds: 13, footnoteScans: 1)),
        ]
        print("Document | Before (pre-scans / builds / footnote scans) | After (same order)")
        print("--- | --- | ---")
        for (name, source, expectedBefore, expectedAfter) in fixtures {
            let before = MarkdownParsing.onWorker {
                ParseSession.withSession(reuse: false) {
                    _ = MarkdownRenderer.renderResult(source)
                    _ = TextStatistics(markdownBody: source)
                    _ = DocumentOutline(markdownBody: source)
                }.1
            }
            let after = DocumentSnapshot(markdown: source).parseCounts
            print("\(name) | \(before.preScans) / \(before.documentBuilds) / \(before.footnoteScans) | "
                  + "\(after.preScans) / \(after.documentBuilds) / \(after.footnoteScans)")
            #expect(before == expectedBefore, "\(name)")
            #expect(after == expectedAfter, "\(name)")
        }
    }

    @Test(arguments: NestingShape.allCases)
    func deepestAcceptedInputOnSmallStack(_ shape: NestingShape) {
        let deepest = shape.source(depthAtMost: ParseLimits.default.maxDepth - 2)
        let source = deepest.source + "\n\n# Heading with $x$\n"
        let snapshot = onSmallStackThread { DocumentSnapshot(markdown: source) }
        #expect(snapshot.renderResult.fallback == nil)
        #expect(snapshot.statistics.words > 0)
        #expect(snapshot.outline.headings.last?.title == "Heading with $x$")
        #expect(snapshot.math.expressionCount == 1)
    }

    @Test func canonicallyEquivalentSourcesAreParsedSeparately() {
        let nfc = "Caf\u{00E9} $x$"
        let nfd = "Cafe\u{0301} $x$"
        #expect(nfc == nfd)
        #expect(!nfc.utf8.elementsEqual(nfd.utf8))
        let ((first, second), counts) = MarkdownParsing.onWorker {
            ParseSession.withSession {
                let first = MarkdownRenderer.renderResult(nfc)
                let second = MarkdownRenderer.renderResult(nfd)
                _ = MarkdownRenderer.renderResult(nfc)
                return (first, second)
            }
        }
        #expect(counts == .init(preScans: 4, documentBuilds: 4))
        #expect(!first.html.utf8.elementsEqual(second.html.utf8))
        #expect(first.html.utf8.elementsEqual(MarkdownRenderer.renderResult(nfc).html.utf8))
        #expect(second.html.utf8.elementsEqual(MarkdownRenderer.renderResult(nfd).html.utf8))
    }

    @Test func asyncSnapshotMatchesBlockingAndHonorsCancellation() async throws {
        let source = Self.mathAndFootnote
        let sync = DocumentSnapshot(markdown: source)
        let snapshot = try #require(await DocumentSnapshot.make(markdown: source))
        #expect(snapshot.renderResult == sync.renderResult)
        #expect(snapshot.statistics == sync.statistics)
        #expect(snapshot.outline == sync.outline)
        expectSameMath(snapshot.math, sync.math)
        #expect(snapshot.parseCounts == sync.parseCounts)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await DocumentSnapshot.make(markdown: source)
        }
        #expect(await cancelled.value == nil)
    }
}
