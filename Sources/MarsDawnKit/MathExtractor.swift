import Foundation
import Markdown

/// Finds inline math (`$…$`, `\(…\)`) and display math (`$$…$$`, `\[…\]`) in raw Markdown.
///
/// CommonMark would otherwise drop TeX backslashes, turn `*` into emphasis and `<…>`
/// into inline HTML. `extract(from:)` swaps each inline expression for an opaque
/// placeholder and turns top-level display math paragraphs into `math` code fences, keeping the
/// line count unchanged so `data-line` numbers still match the editor.
///
/// How it works:
/// 1. The body is parsed once. Math is looked for only inside paragraphs, headings and
///    table cells, and never inside code spans, inline HTML, images, link destinations
///    or titles (link text is scanned). Code blocks, HTML blocks and link reference
///    definitions are never scanned.
/// 2. Inside those regions, expressions must sit on one source line. The first opener
///    wins and may enclose code spans, HTML tags or links completely. Math that would
///    end inside one of them, or cut a link's text, is not extracted. Backslash delimiters
///    do not nest: the first unescaped closer in the opener's zone ends the expression.
/// 3. A top-level paragraph with exactly one multi-line `$$…$$` or `\[…\]` expression
///    becomes a `math` fence with the same number of lines. Blank lines split the paragraph.
/// 4. The rewritten source is parsed again. Each paragraph, heading or cell whose
///    placeholders are not all in plain text, whose links, images, code spans, inline
///    HTML or emphasis changed (beyond what the math itself enclosed), or whose block
///    structure changed, is restored to its original source without math. This repeats
///    at most three times; after that the body is returned unchanged.
///
/// Every parse here, and every walk over its nodes, runs inside a
/// `MarkdownParsing.withDocument` body, on a parsing worker with a 64 MB stack; only
/// strings and counts come back. `extract` blocks the calling thread while that runs. The
/// first parse opens the worker, so the rewrite parses and the per-expression TeX parses
/// nested inside it run inline on the same worker.
///
/// Each round re-parses the body, so the cost is a few times one parse. Limits keep that
/// bounded, and a document over any of them shows its math as source text instead of
/// delaying every preview update by seconds:
/// - bodies over `maxBodyBytes` are not scanned at all;
/// - bodies whose first parse has more than `maxBlocks` block nodes (table cells
///   included: cmark-gfm pads short rows, so a narrow file can hold a huge table) are
///   returned unchanged after that parse;
/// - a body the parsing worker refuses outright — `.tooDeep`, `.tooLarge` or
///   `.tooComplex` under `ParseLimits` — is returned unchanged with no expressions, the
///   same answer as a body without math delimiters. That is what the renderer needs: such a
///   body is shown as escaped source, where TeX belongs as written anyway. A rewrite
///   here could not be checked, because checking it means parsing it.
/// The same is true of a rewrite that the worker refuses although the body was accepted,
/// and of an expression whose own TeX cannot be parsed: that container keeps its source.
///
/// Flow for a renderer:
/// 1. `let extraction = MathExtractor.extract(from: body)`, where `body` is the document
///    with its front matter already removed, as `FrontMatter.split` returns it. Nothing
///    is split off here, and `extraction.markdown` has as many lines as `body`, so a
///    caller's `bodyLineOffset` still maps its `data-line` numbers onto the file.
/// 2. Parse `extraction.markdown` (through `MarkdownParsing.withDocument`).
/// 3. Replace each `Text` node's string with `extraction.segments(in:)`.
/// 4. For a `CodeBlock` where `isMathFence(language:)` is true, render
///    `extraction.tex(forMathFence:code:)` as display math.
///
/// The TeX returned here is raw source, and so is the `.text` around it. Both are
/// unescaped: `escapeHTML` before putting either in element content, and
/// `escapeAttribute` before putting either in a quoted attribute value (`escapeHTML`
/// leaves `"` and `'` alone, so it is not enough for an attribute).
public enum MathExtractor {
    /// Expressions longer than this many Unicode scalars stay as source text.
    public static let maxExpressionLength = 10_000
    /// Only the first this many expressions in a document are extracted.
    public static let maxExpressionCount = 2_000
    /// Bodies larger than this many UTF-8 bytes are not scanned for math.
    public static let maxBodyBytes = 256_000
    /// Bodies with more block nodes than this (including table cells) are not rewritten.
    public static let maxBlocks = 50_000

    /// A piece of a `Text` node after placeholder expansion. Neither case is HTML-escaped.
    public enum Segment: Equatable, Sendable {
        case text(String)
        case math(tex: String, display: Bool)
    }

    /// The rewritten Markdown plus the expressions its placeholders refer to.
    public struct Extraction: Sendable {
        /// Source to hand to `MarkdownParsing.withDocument`. Has the same number of lines
        /// as the input, so `data-line` numbers still address the original file.
        public let markdown: String
        /// Number of extracted expressions, including display blocks.
        public var expressionCount: Int { expressions.count }

        let nonce: String
        let expressions: [Expression]

        /// Splits a `Text` node's string into plain text and math.
        ///
        /// Only placeholders made by this extraction (matching nonce, valid index) are
        /// expanded. Any other U+E000…U+E001 sequence is returned as `.text`, unchanged.
        public func segments(in text: String) -> [Segment] {
            let scalars = Array(text.unicodeScalars)
            var segments: [Segment] = []
            var plain = String.UnicodeScalarView()
            var index = 0
            while index < scalars.count {
                if scalars[index] == MathExtractor.placeholderStart,
                   let (expression, end) = inlineExpression(in: scalars, at: index) {
                    if !plain.isEmpty {
                        segments.append(.text(String(plain)))
                        plain = String.UnicodeScalarView()
                    }
                    segments.append(.math(tex: expression.tex, display: expression.display))
                    index = end
                } else {
                    plain.append(scalars[index])
                    index += 1
                }
            }
            if !plain.isEmpty { segments.append(.text(String(plain))) }
            return segments
        }

        /// The TeX for a code block whose info string passes `isMathFence(language:)`.
        ///
        /// For a fence this extraction made from a display math paragraph, returns the verbatim
        /// source between the delimiters (including any TeX on the delimiter lines).
        /// For a `math` fence the author wrote, returns `code` without its final line
        /// ending. Either way the result is raw TeX: escape it before it reaches a page.
        public func tex(forMathFence language: String?, code: String) -> String {
            if let language, let index = MathExtractor.blockPlaceholderIndex(info: language, nonce: nonce),
               index < expressions.count, expressions[index].isBlock {
                return expressions[index].tex
            }
            // On bytes, not `Character`s: the last grapheme of code ending in CR LF is the
            // pair, so `hasSuffix("\n")` misses it and `dropLast()` would drop both.
            let utf8 = code.utf8
            guard utf8.last == MathByte.newline else { return code }
            var end = utf8.index(before: utf8.endIndex)
            if end > utf8.startIndex, utf8[utf8.index(before: end)] == MathByte.carriageReturn {
                end = utf8.index(before: end)
            }
            return String(decoding: utf8[..<end], as: UTF8.self)
        }

        private func inlineExpression(in scalars: [Unicode.Scalar], at start: Int) -> (Expression, Int)? {
            guard let (index, end) = MathExtractor.parsePlaceholder(scalars, at: start, nonce: nonce),
                  index < expressions.count, !expressions[index].isBlock else { return nil }
            return (expressions[index], end)
        }
    }

    struct Expression: Equatable, Sendable {
        let tex: String
        let display: Bool
        /// True for a display math paragraph rewritten into a fence; those are never expanded from text.
        let isBlock: Bool
    }

    /// Extracts math using a 64-bit nonce from `SystemRandomNumberGenerator`.
    public static func extract(from body: String) -> Extraction {
        if let session = ParseSession.current {
            return session.math.value(for: body, options: false) { extractWithRandomNonce(from: body) }
        }
        return extractWithRandomNonce(from: body)
    }

    private static func extractWithRandomNonce(from body: String) -> Extraction {
        var generator = SystemRandomNumberGenerator()
        return extract(from: body, using: &generator)
    }

    /// Extracts math, drawing the placeholder nonce from `generator` (for tests).
    public static func extract(from body: String, using generator: inout some RandomNumberGenerator) -> Extraction {
        extractCountingWork(from: body, using: &generator).extraction
    }

    /// `extract`, also returning how many steps the extractor itself took: every node it
    /// visits, every line and byte it scans, every entry it searches. Parsing is not counted.
    /// The count depends only on the input, so a test can check that it grows linearly
    /// without timing anything (mars-dawn-kit#15).
    static func extractCountingWork(from body: String, using generator: inout some RandomNumberGenerator) -> (extraction: Extraction, work: Int) {
        let hex = String(generator.next() as UInt64, radix: 16)
        let nonce = String(repeating: "0", count: 16 - hex.count) + hex
        let bytes = body.utf8
        guard bytes.count <= maxBodyBytes,
              bytes.contains(MathByte.dollar) || (bytes.contains(MathByte.backslash) && containsLatexOpener(bytes)) else {
            return (Extraction(markdown: body, nonce: nonce, expressions: []), 0)
        }
        // The whole run happens inside one worker body: the document and every node stay
        // there, and only the rewritten source and the expressions come back.
        let rewritten = MarkdownParsing.withDocument(body, reuseInSession: true) { outcome -> (String, [Expression], Int) in
            guard case .document(let document) = outcome else { return (body, [], 0) }
            var engine = MathExtractionEngine(body: body, nonce: nonce)
            let (markdown, expressions) = engine.run(document)
            return (markdown, expressions, engine.steps + engine.lengthCheckSteps)
        }
        return (Extraction(markdown: rewritten.0, nonce: nonce, expressions: rewritten.1), rewritten.2)
    }

    /// True when a code block's info string names the `math` language (first word, any
    /// ASCII case).
    public static func isMathFence(language: String?) -> Bool {
        guard let language, let first = infoWords(language).first else { return false }
        return asciiCaseInsensitiveEquals(first, "math")
    }

    /// An info string's ASCII space- and tab-delimited words, as UTF-8 slices, the way
    /// cmark-gfm reads the language out of one.
    ///
    /// Split on bytes, not `Character`s: a space carrying a combining mark is a single
    /// grapheme that compares unequal to `" "`, so a `Character` split would run the
    /// language together with what follows it and miss the language entirely. The split
    /// points are ASCII, which never occur inside a multi-byte sequence, so each slice is
    /// whole UTF-8.
    static func infoWords(_ info: String) -> [ArraySlice<UInt8>] {
        let bytes = Array(info.utf8)
        var words: [ArraySlice<UInt8>] = []
        var index = 0
        while index < bytes.count {
            while index < bytes.count, MathByte.isSpaceOrTab(bytes[index]) { index += 1 }
            let start = index
            while index < bytes.count, !MathByte.isSpaceOrTab(bytes[index]) { index += 1 }
            if start < index { words.append(bytes[start..<index]) }
        }
        return words
    }

    // MARK: Placeholders

    static let placeholderStart: Unicode.Scalar = "\u{E000}"
    static let placeholderEnd: Unicode.Scalar = "\u{E001}"

    static func placeholder(index: Int, nonce: [UInt8]) -> [UInt8] {
        Array("\u{E000}\(index):".utf8) + nonce + Array("\u{E001}".utf8)
    }

    /// Parses `U+E000 <index>:<nonce> U+E001` at `start`; returns the index and the end offset.
    static func parsePlaceholder(_ scalars: [Unicode.Scalar], at start: Int, nonce: String) -> (Int, Int)? {
        var position = start
        guard position < scalars.count, scalars[position] == placeholderStart else { return nil }
        position += 1
        let digitsStart = position
        var index = 0
        while position < scalars.count, position - digitsStart < 10, let digit = asciiDigit(scalars[position]) {
            index = index * 10 + digit
            position += 1
        }
        let digitCount = position - digitsStart
        // 1–9 digits, no leading zeros.
        guard (1...9).contains(digitCount),
              digitCount == 1 || scalars[digitsStart] != "0",
              position < scalars.count, scalars[position] == ":" else { return nil }
        position += 1
        for expected in nonce.unicodeScalars {
            guard position < scalars.count, scalars[position] == expected else { return nil }
            position += 1
        }
        guard position < scalars.count, scalars[position] == placeholderEnd else { return nil }
        return (index, position + 1)
    }

    /// Every well-formed placeholder with this nonce in `string`, in order.
    static func placeholderIndices(in string: String, nonce: String) -> [Int] {
        guard string.unicodeScalars.contains(placeholderStart) else { return [] }
        let scalars = Array(string.unicodeScalars)
        var indices: [Int] = []
        var position = 0
        while position < scalars.count {
            if let (index, end) = parsePlaceholder(scalars, at: position, nonce: nonce) {
                indices.append(index)
                position = end
            } else {
                position += 1
            }
        }
        return indices
    }

    /// The index in an info string of exactly the form `math <placeholder>`.
    ///
    /// Lower case only, because this reads back an info string the extractor wrote itself;
    /// the nonce is what actually keeps an authored fence out.
    static func blockPlaceholderIndex(info: String, nonce: String) -> Int? {
        let words = infoWords(info)
        guard words.count == 2, words[0].elementsEqual("math".utf8) else { return nil }
        let scalars = Array(String(decoding: words[1], as: UTF8.self).unicodeScalars)
        guard let (index, end) = parsePlaceholder(scalars, at: 0, nonce: nonce), end == scalars.count else { return nil }
        return index
    }

    private static func asciiDigit(_ scalar: Unicode.Scalar) -> Int? {
        ("0"..."9").contains(scalar) ? Int(scalar.value - 48) : nil
    }
}
