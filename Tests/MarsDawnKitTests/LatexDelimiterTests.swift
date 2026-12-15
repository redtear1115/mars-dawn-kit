import Foundation
import Testing
@testable import MarsDawnKit

struct LatexDelimiterTests {
    @Test func inlineAndDisplaySegments() {
        #expect(segments(#"Before \(x^2\), then \[x\] after."#) == [
            .text("Before "), .math(tex: "x^2", display: false),
            .text(", then "), .math(tex: "x", display: true), .text(" after."),
        ])
    }

    @Test func dollarAndLatexSegmentsAreIdentical() {
        #expect(segments(#"Before \(x^2\), then \[x\] after."#) == segments("Before $x^2$, then $$x$$ after."))
    }

    @Test(arguments: ["\n", "\r\n", "\r"])
    func multiLineDisplayBecomesAMatchingFence(lineEnding: String) throws {
        let latex = ["Intro", "", #"\[ x"#, #"a \\[2pt] b"#, #"y \]"#, "", "After"].joined(separator: lineEnding)
        let dollars = ["Intro", "", "$$ x", #"a \\[2pt] b"#, "y $$", "", "After"].joined(separator: lineEnding)
        var latexGenerator = MathRenderingTests.SplitMix64(state: 309)
        var dollarGenerator = latexGenerator
        let extraction = MathExtractor.extract(from: latex, using: &latexGenerator)
        let equivalent = MathExtractor.extract(from: dollars, using: &dollarGenerator)

        #expect(extraction.expressionCount == 1)
        #expect(extraction.markdown == equivalent.markdown)
        let lines = extraction.markdown.components(separatedBy: lineEnding)
        #expect(lines.count == latex.components(separatedBy: lineEnding).count)
        let openingLine = try #require(lines.dropFirst(2).first)
        #expect(openingLine.hasPrefix("```math "))
        #expect(lines.dropFirst(4).first == "```")
        #expect(extraction.tex(forMathFence: String(openingLine.dropFirst(3)), code: "")
            == [" x", #"a \\[2pt] b"#, "y "].joined(separator: lineEnding))
    }

    @Test(arguments: [
        #"\\(x\\)"#, #"\\[x\\]"#, #"\(x\\)"#, #"\[x\\]"#,
        #"\(x"#, #"\[x"#, #"\(\)"#, #"\( \)"#, #"\[\]"#, #"\[ \]"#,
        "\\(x\ny\\)", "Text \\[x\ny\\]", "\\[\nx\n\nx\n\\]",
        "> \\[\n> x\n> \\]", "- \\[\n  x\n  \\]",
        "\\[\nx \\] y\n\\]", "\\[\nx\n\\\\]",
        #"\\(x\)"#, #"\\[x\]"#,
    ])
    func incompleteEscapedOrUnsupportedExpressionsStayLiteral(source: String) {
        let extraction = MathExtractor.extract(from: source)
        #expect(extraction.markdown == source)
        #expect(extraction.expressionCount == 0)
    }

    @Test func oddBackslashRunsOpenAndCloseMath() {
        #expect(segments(#"\\\(x\\\) \\\[y\\\]"#) == [
            .text(#"\\"#), .math(tex: #"x\\"#, display: false),
            .text(#" \\"#), .math(tex: #"y\\"#, display: true),
        ])
    }

    @Test func evenBackslashRunsDoNotCloseMath() {
        #expect(segments(#"\(x\\)y\) \[x\\]y\]"#) == [
            .math(tex: #"x\\)y"#, display: false), .text(" "), .math(tex: #"x\\]y"#, display: true),
        ])
    }

    @Test func evenBackslashesBeforeAMultiLineCloserKeepItOpen() {
        var latexGenerator = MathRenderingTests.SplitMix64(state: 309)
        var dollarGenerator = latexGenerator
        let extraction = MathExtractor.extract(from: "\\[\nx\\\\]\ny\n\\]", using: &latexGenerator)
        #expect(extraction.expressionCount == 1)
        #expect(extraction.markdown == MathExtractor.extract(from: "$$\nx\\\\]\ny\n$$", using: &dollarGenerator).markdown)
    }

    @Test(arguments: [
        ("`\\(a\\)` and \\(b\\)", "b"), (#"<a title="\(x\)"> \(y\)"#, "y"),
        (#"[l](\(x\)) \(y\)"#, "y"), (#"![\(x\)](p) \(y\)"#, "y"),
    ])
    func protectedZonesDoNotSwallowLaterMath(source: String, expected: String) {
        #expect(segments(source).compactMap { if case .math(let tex, _) = $0 { tex } else { nil } } == [expected])
    }

    @Test(arguments: [
        "`\\(x\\)`", "```\n\\(x\\)\n```", "    \\(x\\)", "<div>\n\\(x\\)\n</div>",
        #"Text <a title="\(x\)">link</a>."#, #"[link](\(x\))"#, #"[link](u "\(x\)")"#,
        #"![\(x\)](image.png)"#, "\\(a `b\\)` c", "`\\(a` b\\)", #"[link \(x](u) y\)"#,
        #"\[a <span title="\]">b</span> c"#,
    ])
    func protectedZonesKeepSource(source: String) {
        let extraction = MathExtractor.extract(from: source)
        #expect(extraction.markdown == source)
        #expect(extraction.expressionCount == 0)
    }

    @Test func firstCloserEndsAnExpressionWithoutNesting() {
        #expect(segments(#"\( a \( b \) c \)"#) == [
            .math(tex: #" a \( b "#, display: false), .text(#" c \)"#),
        ])
    }

    @Test func firstOpenerWinsAcrossDelimiterKinds() {
        #expect(segments(#"\( a $ b \) and $a \( b$ c \)"#) == [
            .math(tex: " a $ b ", display: false), .text(" and "),
            .math(tex: #"a \( b"#, display: false), .text(#" c \)"#),
        ])
        #expect(segments(#"\[a $$b$$ c\] and $$a \[b\] c$$"#) == [
            .math(tex: "a $$b$$ c", display: true), .text(" and "),
            .math(tex: #"a \[b\] c"#, display: true),
        ])
    }

    @Test(arguments: [
        #"## Head \(x\)"#, #"- Item \(x\)"#, #"> Quote \(x\)"#,
        "| Math |\n| --- |\n| \\(x\\) |", #"[link \(x\)](u)"#,
    ])
    func mathWorksInInlineContainers(source: String) {
        #expect(segments(source).contains(.math(tex: "x", display: false)))
    }

    @Test(arguments: [
        "a *b* _c_ <d>e `f`", #"a \\ b"#, #"a \\[2pt] b"#, #"\begin{matrix} a \\ b \end{matrix}"#,
    ])
    func texSurvivesMarkdownParsingVerbatim(tex: String) {
        #expect(segments("Before \\(\(tex)\\) after") == [
            .text("Before "), .math(tex: tex, display: false), .text(" after"),
        ])
    }

    @Test func fastPathProcessesMathWithoutDollars() {
        var generator = MathRenderingTests.SplitMix64(state: 309)
        let latex = MathExtractor.extractCountingWork(from: #"\(x\)"#, using: &generator)
        let plain = MathExtractor.extractCountingWork(from: "Plain *Markdown*.", using: &generator)
        #expect(latex.extraction.expressionCount == 1)
        #expect(latex.work > 0)
        #expect(plain.work == 0)
    }

    @Test func workScalesLinearly() {
        func work(_ count: Int) -> Int {
            var generator = MathRenderingTests.SplitMix64(state: 309)
            let source = String(repeating: #"\(x\) "#, count: count)
            let result = MathExtractor.extractCountingWork(from: source, using: &generator)
            #expect(result.extraction.expressionCount == count)
            return result.work
        }

        let small = work(100)
        let large = work(800)
        #expect(small > 0)
        #expect(large <= small * 10, "\(small) → \(large) steps for 8× the input")
    }

    @Test func expressionCountLimitApplies() {
        let source = String(repeating: #"\(x\) "#, count: MathExtractor.maxExpressionCount) + #"\[y\]"#
        let extraction = MathExtractor.extract(from: source)
        #expect(extraction.expressionCount == MathExtractor.maxExpressionCount)
        #expect(extraction.markdown.hasSuffix(#" \[y\]"#))
    }

    @Test func alternatingOverlongOpenersReuseLengthChecks() {
        func work(_ scale: Int) -> Int {
            var generator = MathRenderingTests.SplitMix64(state: 309)
            let openers = String(repeating: #"\( \[ "#, count: 50 * scale)
            let tex = String(repeating: "α", count: MathExtractor.maxExpressionLength + 1_000 * scale)
            let source = openers + tex + #"\) \]"#
            let result = MathExtractor.extractCountingWork(from: source, using: &generator)
            #expect(result.extraction.expressionCount == 0)
            #expect(result.extraction.markdown == source)
            return result.work
        }

        let small = work(1)
        let large = work(8)
        #expect(small > 0)
        #expect(large <= small * 3, "\(small) → \(large) steps")
    }

    @Test func expressionLengthAndBodyLimitsApply() {
        let overlong = String(repeating: "x", count: MathExtractor.maxExpressionLength + 1)
        let expression = "\\(\(overlong)\\)"
        let block = "\\[\n\(overlong)\n\\]"
        let body = #"\(x\) "# + String(repeating: "a", count: MathExtractor.maxBodyBytes)
        for source in [expression, block, body] {
            let extraction = MathExtractor.extract(from: source)
            #expect(extraction.expressionCount == 0)
            #expect(extraction.markdown == source)
        }
    }

    @Test(arguments: [(#"\(x\)"#, "$x$"), (#"\[x\]"#, "$$x$$")])
    func htmlMatchesDollarSyntax(latex: String, dollars: String) {
        let html = MarkdownRenderer.render("Before \(latex) after.")
        #expect(html.contains("class=\"math-"))
        #expect(html == MarkdownRenderer.render("Before \(dollars) after."))
    }

    @Test func codeSpanKeepsTheDelimitersInHTML() {
        #expect(MarkdownRenderer.render("`\\(x\\)`").contains(#"<code>\(x\)</code>"#))
    }

    private func segments(_ source: String) -> [MathExtractor.Segment] {
        let extraction = MathExtractor.extract(from: source)
        return extraction.segments(in: extraction.markdown)
    }
}
