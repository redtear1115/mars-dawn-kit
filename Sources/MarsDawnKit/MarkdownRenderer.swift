import Foundation
import Markdown

/// Converts Markdown source into the HTML fragment consumed by the preview page.
///
/// Every block element carries a `data-line` attribute (1-based source line) so the
/// preview can be diffed incrementally and scroll-synced with the editor.
///
/// Front matter (see `FrontMatter`) is not parsed as Markdown. It renders first, as a
/// collapsed `details.front-matter` block holding a table of its `key: value` pairs or its
/// escaped text, and the body's `data-line` values stay file line numbers. Print and PDF
/// export hide the block (preview.css).
///
/// TeX math is lifted out of the body by `MathExtractor` before the body is parsed, and comes
/// back as elements holding only the HTML-escaped TeX; `preview.js` hands each one to KaTeX.
/// See `mathHTML` for the shape. A body with no `$` in it is not scanned at all and renders
/// exactly as it did before math existed.
public enum MarkdownRenderer {
    public struct Options: Sendable {
        /// Maps an image `src` as written in the document to the URL the preview should load.
        public var resolveImageSource: @Sendable (String) -> String
        /// Documents larger than this many UTF-8 bytes render as their escaped source.
        /// Defaults to `ParseLimits.defaultMaxBytes` (16 MiB); `nil` means no limit.
        public var maxBytes: Int?
        /// Documents with more nodes than this render as their escaped source.
        public var maxNodes: Int
        /// The summary of the front-matter block. Rendered as escaped text; the app passes a
        /// localised string.
        public var frontMatterLabel: String
        /// The accessible name of a footnote's way back to where it was referenced, followed by
        /// the footnote's number (#44). The app passes a localised string.
        public var footnoteBackLabel: String
        /// Renders every soft break (a newline inside a paragraph) as `<br>`, as HackMD and GitHub
        /// comments do, instead of leaving it to the browser to show as a space (#129). `false`
        /// (the default) is CommonMark.
        ///
        /// Independently of this, a soft break between two CJK characters renders as nothing when
        /// the option is off (`CJKLineJoining`); with it on, the line break is kept.
        public var softBreaksAsLineBreaks: Bool

        public init(
            maxBytes: Int? = ParseLimits.defaultMaxBytes,
            maxNodes: Int = ParseLimits.defaultMaxNodes,
            frontMatterLabel: String = "Document info",
            footnoteBackLabel: String = "Back to reference",
            softBreaksAsLineBreaks: Bool = false,
            resolveImageSource: @escaping @Sendable (String) -> String = { $0 }
        ) {
            self.maxBytes = maxBytes
            self.maxNodes = maxNodes
            self.frontMatterLabel = frontMatterLabel
            self.footnoteBackLabel = footnoteBackLabel
            self.softBreaksAsLineBreaks = softBreaksAsLineBreaks
            self.resolveImageSource = resolveImageSource
        }

        var parseLimits: ParseLimits {
            ParseLimits(maxBytes: maxBytes, maxNodes: maxNodes)
        }
    }

    /// Why a document rendered as its escaped source instead of as Markdown.
    public enum FallbackReason: Sendable, Equatable {
        /// The document nests `depth` levels deep, too deep to render safely.
        case tooDeep(depth: Int)
        /// The document is larger than `Options.maxBytes`.
        case tooLarge
        /// The document has more nodes than `Options.maxNodes`, or tables too costly to build.
        case tooComplex
    }

    public struct RenderResult: Sendable, Equatable {
        public let html: String
        /// Set when `html` is the escaped source rather than rendered Markdown.
        public let fallback: FallbackReason?
    }

    /// Renders `markdown` to HTML. A document larger than `options.maxBytes` renders as its
    /// escaped source in a `pre.source-fallback`. So does a document nested too deeply to
    /// render safely, except that its front matter, if any, still renders as usual and the
    /// fallback holds only the body.
    ///
    /// Parses and renders on a parsing worker and blocks until done (see `MarkdownParsing`).
    public static func render(_ markdown: String, options: Options = Options()) -> String {
        renderResult(markdown, options: options).html
    }

    /// Like `render`, also saying whether the source fallback was used and why.
    public static func renderResult(_ markdown: String, options: Options = Options()) -> RenderResult {
        if let tooLarge = tooLargeResult(markdown, options: options) { return tooLarge }
        return markingLanguage(of: markdown, in: renderSplit(markdown, options: options))
    }

    /// Like `render`, waiting for a parsing worker without blocking.
    /// Returns `nil` only if the task was cancelled before rendering started.
    public static func renderResult(_ markdown: String, options: Options = Options()) async -> RenderResult? {
        if let tooLarge = tooLargeResult(markdown, options: options) { return tooLarge }
        // Pulling the math out parses the body itself, so it has to happen on a worker too,
        // and this overload must not block its caller doing it. Inside `onWorker` every
        // nested `withDocument` runs inline on that one worker, so the extraction and the
        // render still take one worker slot between them, as the render alone did before.
        return await MarkdownParsing.onWorker { markingLanguage(of: markdown, in: renderSplit(markdown, options: options)) }
    }

    /// `result` with the language marker in front when `markdown` is Japanese (kit #164), and
    /// `result` itself otherwise, byte for byte. The marker becomes the fragment's first node, so
    /// it must go in front of HTML whose own first node the renderer wrote: front matter, a block,
    /// the html-block wrapper or the source fallback, never a document's raw markup. `preview.js`
    /// recognises it only there. A document over the byte limit is never scanned and gets none.
    private static func markingLanguage(of markdown: String, in result: RenderResult) -> RenderResult {
        guard let tag = ContentLanguage.detect(markdown: markdown) else { return result }
        return RenderResult(html: ContentLanguage.markerHTML(tag) + result.html, fallback: result.fallback)
    }

    /// Splits off the front matter, lifts the math out and renders what is left. Parses, so it
    /// blocks unless it is already on a parsing worker.
    private static func renderSplit(_ markdown: String, options: Options) -> RenderResult {
        var extractMath = true
        var extractFootnotes = true
        while true {
            let split = SplitSource(markdown, options: options, extractMath: extractMath, extractFootnotes: extractFootnotes)
            let result = MarkdownParsing.withDocument(split.parsedBody, options: options.parseLimits) { outcome in
                renderResult(outcome, split: split, options: options)
            }
            // Defence in depth (#187): a placeholder the parse split apart is never expanded, so its
            // pieces would reach the page, different on every render (the nonce is random). When this
            // extraction made placeholders and more placeholder scalars came out than went in, render
            // again with the math left as source text. Costs nothing for a document without math.
            // A leak is a piece of this extraction's random nonce in the output (a placeholder cut
            // short keeps most of it; 8 hex digits cannot occur by chance), or more scalars than the
            // whole source holds (front matter included, as `result.html` renders it).
            let nonce = split.math.nonce
            if extractMath, split.math.expressionCount > 0,
               result.html.contains(nonce.prefix(8)) || result.html.contains(nonce.suffix(8))
                || placeholderScalarCount(result.html) > placeholderScalarCount(markdown) {
                extractMath = false
                continue
            }
            // The same for footnote references (#159): one that ends up where text is not expanded
            // (inside code, say) would show U+E002 ... U+E003 and the nonce. Render again with the
            // footnotes left as the source text they are to a parser that has none (a definition
            // is escaped so that it is not read as a link reference definition).
            if extractFootnotes, leaks(split.footnotes, in: result.html) {
                extractFootnotes = false
                continue
            }
            return result
        }
    }

    /// Whether `html` holds a piece of `footnotes`' random nonce. Only the nonce counts: a page
    /// can hold U+E002 / U+E003 without a leak (`&#xE002;` in the source decodes to one), but
    /// not a nonce it was not given. A placeholder cut anywhere leaves 8 of the 16 hex digits
    /// at one end. A document without references has no placeholders to leak. Runs on every
    /// render of a document with footnotes, so it reads the UTF-8 in place and copies nothing.
    private static func leaks(_ footnotes: FootnoteExtraction, in html: String) -> Bool {
        guard !footnotes.references.isEmpty else { return false }
        let nonce: [UInt8] = Array(footnotes.nonce.utf8)
        let head: [UInt8] = Array(nonce.prefix(8))
        let tail: [UInt8] = Array(nonce.suffix(8))
        var page: String = html
        let found: Bool = page.withUTF8 { (bytes: UnsafeBufferPointer<UInt8>) -> Bool in
            return containsBytes(bytes, head) || containsBytes(bytes, tail)
        }
        return found
    }

    /// Whether `needle` occurs in `haystack`.
    private static func containsBytes(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        guard let base = haystack.baseAddress, !needle.isEmpty, haystack.count >= needle.count else { return false }
        var found = false
        needle.withUnsafeBufferPointer { (pattern: UnsafeBufferPointer<UInt8>) -> Void in
            if let pointer = pattern.baseAddress, memmem(base, haystack.count, pointer, pattern.count) != nil { found = true }
        }
        return found
    }

    /// How many U+E000 / U+E001 scalars `text` holds (the private-use pair math placeholders use).
    private static func placeholderScalarCount(_ text: String) -> Int {
        // UTF-8: U+E000 is EE 80 80 and U+E001 is EE 80 81.
        let bytes = Array(text.utf8)
        var count = 0
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0xEE, bytes[index + 1] == 0x80, bytes[index + 2] == 0x80 || bytes[index + 2] == 0x81 {
                count += 1
                index += 3
            } else {
                index += 1
            }
        }
        return count
    }

    /// A document split into its front matter, rendered up front (it is never parsed as
    /// Markdown), and the body to parse.
    ///
    /// The body is parsed on its own, so cmark treats its start as a document start: a
    /// U+FEFF right after the closing delimiter is dropped as a byte order mark, where it
    /// would otherwise have been text. Everything else matches parsing the body in place.
    private struct SplitSource: Sendable {
        /// The rendered front matter, or "" when there is none.
        let frontMatterHTML: String
        /// The body as written. This, not `parsedBody`, is what the source fallback shows.
        let body: String
        /// `body` with its math swapped for placeholders: the source that is parsed. Has the
        /// same number of lines as `body`, so `data-line` numbers still address the file.
        let parsedBody: String
        /// The expressions `parsedBody`'s placeholders stand for.
        let math: MathExtractor.Extraction
        /// The footnotes taken out of the body after the math (#44).
        let footnotes: FootnoteExtraction
        let bodyLineOffset: Int

        init(_ markdown: String, options: Options, extractMath: Bool = true, extractFootnotes: Bool = true) {
            let (frontMatter, body, offset) = FrontMatter.split(markdown)
            if let frontMatter {
                frontMatterHTML = MarkdownRenderer.frontMatterHTML(frontMatter, label: options.frontMatterLabel)
                self.body = String(body)
            } else {
                frontMatterHTML = ""
                self.body = markdown
            }
            math = extractMath
                ? MathExtractor.extract(from: self.body)
                : MathExtractor.Extraction(markdown: self.body, nonce: "", expressions: [])
            // After the math, so `$[^1]$` stays TeX.
            footnotes = extractFootnotes
                ? FootnoteExtractor.extract(from: math.markdown)
                : FootnoteExtraction(markdown: FootnoteExtractor.neutralizingDefinitions(in: math.markdown), nonce: "", references: [], notes: [], unreferenced: [])
            parsedBody = footnotes.markdown
            bodyLineOffset = offset
        }
    }

    /// The byte limit applies to the whole file, front matter included. A file over it isn't
    /// split or parsed at all, and the fallback holds the whole source.
    private static func tooLargeResult(_ markdown: String, options: Options) -> RenderResult? {
        guard let maxBytes = options.parseLimits.maxBytes, markdown.utf8.count > maxBytes else { return nil }
        return RenderResult(html: sourceFallbackHTML(markdown), fallback: .tooLarge)
    }

    private static func renderResult(_ outcome: ParseOutcome, split: SplitSource, options: Options) -> RenderResult {
        switch outcome {
        case .document(let document):
            let escapes = EscapeMap(source: split.parsedBody, document: document, limits: options.parseLimits)
            var visitor = HTMLVisitor(options: options, lineOffset: split.bodyLineOffset, math: split.math, footnotes: split.footnotes,
                                      source: split.parsedBody, escapes: escapes)
            let body = visitor.visit(document)
            return RenderResult(html: split.frontMatterHTML + body + footnotesHTML(split, options: options), fallback: nil)
        case .tooDeep(let depth):
            return sourceFallback(split, reason: .tooDeep(depth: depth))
        case .tooLarge:
            // Not expected: the whole file was checked first, and the body is no larger.
            return sourceFallback(split, reason: .tooLarge)
        case .tooComplex:
            return sourceFallback(split, reason: .tooComplex)
        }
    }

    /// The footnotes section after the body, or "" when there are none (#44). It carries no
    /// `data-line`: its notes stand at the end, not where they were written, and the preview's
    /// scroll sync reads only lines that rise down the page.
    ///
    /// Every `id` and `href` here is made of numbers: `fn:N`, `fnref:N` and `fnref:N:k` for the
    /// k-th reference. A label is never written out, and `slugify` never makes a `:`, so no
    /// heading can take one of these. Each note is rendered by this renderer, with the same
    /// escaping and raw-HTML rules as the body, and without `data-line` or heading `id`s.
    private static func footnotesHTML(_ split: SplitSource, options: Options) -> String {
        let footnotes = split.footnotes
        guard !footnotes.isEmpty else { return "" }
        var html = "<section class=\"footnotes\">\n"
        if !footnotes.notes.isEmpty {
            html += "<ol>\n"
            for note in footnotes.notes {
                var backlinks = ""
                for occurrence in 1...max(note.referenceCount, 1) {
                    let target = occurrence == 1 ? "fnref:\(note.number)" : "fnref:\(note.number):\(occurrence)"
                    let label = escapeAttribute(options.footnoteBackLabel + " \(note.number)")
                    let mark = occurrence == 1 ? "\u{21A9}" : "\u{21A9}<sup>\(occurrence)</sup>"
                    backlinks += " <a href=\"#\(target)\" class=\"footnote-backref\" aria-label=\"\(label)\">\(mark)</a>"
                }
                html += "<li id=\"fn:\(note.number)\">" + noteHTML(note.markdown, split: split, options: options, appending: backlinks) + "</li>\n"
            }
            html += "</ol>\n"
        }
        if !footnotes.unreferenced.isEmpty {
            html += "<ul class=\"footnotes-unreferenced\">\n"
            for markdown in footnotes.unreferenced {
                html += "<li>" + noteHTML(markdown, split: split, options: options, appending: "") + "</li>\n"
            }
            html += "</ul>\n"
        }
        return html + "</section>\n"
    }

    /// One note's Markdown as HTML, with `appending` (its backlinks) inside its last paragraph.
    /// A note too deep or too large for the renderer is its escaped text, like the body.
    private static func noteHTML(_ markdown: String, split: SplitSource, options: Options, appending: String) -> String {
        let rendered = MarkdownParsing.withDocument(markdown, options: options.parseLimits) { outcome -> String in
            guard case .document(let document) = outcome else {
                return "<p>" + escapeHTML(markdown) + "</p>\n"
            }
            let escapes = EscapeMap(source: markdown, document: document, limits: options.parseLimits)
            var visitor = HTMLVisitor(options: options, lineOffset: 0, math: split.math, footnotes: split.footnotes, source: markdown,
                                      escapes: escapes, inNote: true)
            return visitor.visit(document)
        }
        guard !appending.isEmpty else { return rendered }
        if rendered.hasSuffix("</p>\n") {
            return String(rendered.dropLast("</p>\n".count)) + appending + "</p>\n"
        }
        return rendered + appending
    }

    /// The one fallback for every document that isn't rendered; only the reason differs.
    /// Front matter still renders, and the body keeps its file line numbers.
    private static func sourceFallback(_ split: SplitSource, reason: FallbackReason) -> RenderResult {
        let fallback = sourceFallbackHTML(split.body, firstLine: split.bodyLineOffset + 1)
        return RenderResult(html: split.frontMatterHTML + fallback, fallback: reason)
    }

    static func sourceFallbackHTML(_ source: String, firstLine: Int = 1) -> String {
        #"<pre class="source-fallback" data-line=""# + String(firstLine) + #"">"# + escapeHTML(source) + "</pre>"
    }

    /// `<details class="front-matter" data-line="1"><summary>label</summary>`, then a table
    /// of the pairs or a `<pre>` of the inner lines, then `</details>`. Everything taken from
    /// the document or the label is escaped text: no links, no markup, no attributes.
    static func frontMatterHTML(_ frontMatter: FrontMatter, label: String) -> String {
        var html = #"<details class="front-matter" data-line=""# + String(frontMatter.lineRange.lowerBound)
            + #""><summary>"# + frontMatterText(label) + "</summary>"
        if let pairs = frontMatter.pairs {
            html += "<table><tbody>"
            for pair in pairs {
                html += "<tr><th>" + frontMatterText(pair.key) + "</th><td>" + frontMatterText(pair.value) + "</td></tr>"
            }
            html += "</tbody></table>"
        } else {
            html += "<pre>" + frontMatterText(frontMatter.lines.joined(separator: "\n")) + "</pre>"
        }
        return html + "</details>\n"
    }

    /// One TeX expression, as the element `preview.js` hands to KaTeX.
    ///
    /// Three shapes, and the class is the whole of what the page reads besides the text:
    ///   - `<span class="math-inline">` — `$…$`;
    ///   - `<span class="math-inline math-display">` — `$$…$$` that stayed inside a
    ///     paragraph, heading or cell, so it has to be an inline element, but is still set
    ///     in display mode;
    ///   - `<div class="math-block" data-line="N">` — a `math` fence, written or rewritten
    ///     from a top-level `$$` paragraph.
    ///
    /// The element holds the TeX and nothing else, escaped by the same `escapeHTML` as any
    /// other text: `preview.js` reads it back with `textContent`, so `</span><script>` in an
    /// expression is TeX to KaTeX and never markup to the parser. There is no attribute
    /// carrying TeX and none carrying options.
    static func mathHTML(tex: String, display: Bool, lineAttribute: String?) -> String {
        guard let lineAttribute else {
            let classes = display ? "math-inline math-display" : "math-inline"
            return "<span class=\"\(classes)\">\(escapeHTML(tex))</span>"
        }
        return "<div class=\"math-block\"\(lineAttribute)>\(escapeHTML(tex))</div>\n"
    }

    /// Escaped text for the front-matter block, through the shared `escapeHTML`. NUL becomes
    /// U+FFFD first, as cmark does for the Markdown body, so no raw NUL reaches the page.
    package static func frontMatterText(_ text: String) -> String {
        guard text.utf8.contains(0) else { return escapeHTML(text) }
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            scalars.append(scalar == "\u{0}" ? "\u{FFFD}" : scalar)
        }
        return escapeHTML(String(scalars))
    }
}

// MARK: - Visitor

private struct HTMLVisitor: MarkupVisitor {
    let options: MarkdownRenderer.Options
    /// Source lines before the parsed text (the front matter), added to every `data-line`.
    let lineOffset: Int
    /// The math taken out of the body before it was parsed.
    let math: MathExtractor.Extraction
    /// The footnotes taken out of the body before it was parsed.
    let footnotes: FootnoteExtraction
    /// Rendering a footnote's own text: no `data-line`, no heading `id` (#44).
    let inNote: Bool
    /// The Markdown that was parsed, for what only its characters say (`~` versus `~~`, `\=`).
    let source: SourceBytes
    /// Which `=` and `^` were escaped, for `InlineMarks` (#133).
    let escapes: EscapeMap
    /// Every heading's `id`, in document order, worked out before any heading is written.
    private var headingIDs: [String] = []
    private var headingIndex = 0
    /// Every heading's level and title, in the same order, for `[TOC]`.
    private var tocEntries: [(level: Int, title: String)] = []
    private var tocRendered = false
    private var tightListStack: [Bool] = []
    /// Whether the parsed Markdown has `:::` in it anywhere: only then are containers looked for.
    private let containers: Bool
    /// The source, for telling a marker from an escaped one; nil without `:::` in the document.
    private let calloutSource: Callouts.Source?
    /// Paragraphs that end in a `:::` closer a list absorbed: how many inline children to keep (#135).
    private var trims: [Callouts.Position: Int] = [:]
    /// Set while a callout or spoiler title is written: raw HTML in it is escaped as text (#300).
    private var escapingInlineHTML = false

    init(options: MarkdownRenderer.Options, lineOffset: Int, math: MathExtractor.Extraction,
         footnotes: FootnoteExtraction, source: String, escapes: EscapeMap = .none, inNote: Bool = false) {
        self.options = options
        self.source = SourceBytes(source)
        containers = Callouts.mayContainContainers(source)
        calloutSource = containers ? Callouts.Source(source) : nil
        self.escapes = escapes
        self.lineOffset = lineOffset
        self.math = math
        self.footnotes = footnotes
        self.inNote = inNote
    }

    mutating func defaultVisit(_ markup: any Markup) -> String {
        visitChildren(markup)
    }

    private mutating func visitChildren(_ markup: any Markup) -> String {
        visitChildren(markup, children: Array(markup.children))
    }

    /// `children` of `markup`, or some of them (the part of a paragraph between two markers).
    private mutating func visitChildren(_ markup: any Markup, children: [any Markup]) -> String {
        // `<` first: an autolink's text is its URL, and `^` or `==` in it is not a mark.
        if markup is InlineContainer,
           let pieces = InlineMarks.pieces(of: children, escapes: escapes, scanText: !Self.isAutolink(markup)) {
            return markedHTML(pieces, children: children)
        }
        var html = ""
        for index in children.indices {
            html += visitInline(children, at: index)
        }
        return html
    }

    /// Whether `markup` is a link whose text is its address (`<https://x>`, `<a@b.c>`, `www.x`):
    /// `^` or `==` in an address is not a mark. Read from the link itself, not source positions.
    private static func isAutolink(_ markup: any Markup) -> Bool {
        guard let link = markup as? Link, let destination = link.destination else { return false }
        let text = link.plainText
        return destination == text || destination == "mailto:" + text || destination == "http://" + text
    }

    /// `children[index]` rendered, a soft break by what stands either side of it (#129).
    private mutating func visitInline(_ children: [any Markup], at index: Int) -> String {
        guard children[index] is SoftBreak else { return visit(children[index]) }
        return softBreak(
            before: index > 0 ? visibleEdge(of: children[index - 1], last: true) : nil,
            after: index + 1 < children.count ? visibleEdge(of: children[index + 1], last: false) : nil
        )
    }

    /// A soft break between the characters a reader sees either side of it: nothing between two
    /// CJK characters, `<br>` when soft breaks are line breaks, a newline otherwise (#129).
    private func softBreak(before: Unicode.Scalar?, after: Unicode.Scalar?) -> String {
        if options.softBreaksAsLineBreaks { return "<br>\n" }
        guard let before, let after else { return "\n" }
        return CJKLineJoining.isCJK(before) && CJKLineJoining.isCJK(after) ? "" : "\n"
    }

    /// The last (`last` true) or first character `node` shows, or nil if it shows none there (an
    /// image, a break). Paired `==` and `^` are tags, not characters (#133), so a container with
    /// marks is read through its pieces; `CJKLineJoining` alone would see the delimiters.
    private func visibleEdge(of node: any Markup, last: Bool) -> Unicode.Scalar? {
        switch node {
        case let text as Text:
            return last ? text.string.unicodeScalars.last : text.string.unicodeScalars.first
        case let code as InlineCode:
            return last ? code.code.unicodeScalars.last : code.code.unicodeScalars.first
        case is Image, is SoftBreak, is LineBreak, is InlineHTML, is SymbolLink:
            return nil
        default:
            let children = Array(node.children)
            guard !children.isEmpty else { return nil }
            if node is InlineContainer, let pieces = InlineMarks.pieces(of: children, escapes: escapes, scanText: !Self.isAutolink(node)) {
                return visibleEdge(of: pieces, children: children, from: last ? pieces.count - 1 : 0, last: last)
            }
            return visibleEdge(of: children[last ? children.count - 1 : 0], last: last)
        }
    }

    /// The first character shown walking from `pieces[start]` towards the edge `last` names: back
    /// when `last`, forward otherwise. Mark tags show nothing and are passed over.
    private func visibleEdge(of pieces: [InlineMarks.Piece], children: [any Markup], from start: Int, last: Bool) -> Unicode.Scalar? {
        var index = start
        while pieces.indices.contains(index) {
            switch pieces[index] {
            case .open, .close:
                break
            case .text(let string, _):
                if let scalar = last ? string.unicodeScalars.last : string.unicodeScalars.first { return scalar }
            case .node(let child):
                return visibleEdge(of: children[child], last: last)
            }
            index += last ? -1 : 1
        }
        return nil
    }

    /// An inline container's children with its `==mark==` and `^sup^` written as `<mark>` and
    /// `<sup>` (#133). Pieces of text are rendered as a `Text` node's would be.
    private mutating func markedHTML(_ pieces: [InlineMarks.Piece], children: [any Markup]) -> String {
        var html = ""
        // A text split into many pieces is checked against its source once, not once per piece.
        var verbatim: [Int: Bool] = [:]
        for (index, piece) in pieces.enumerated() {
            switch piece {
            case .text(let string, let child):
                var searchable = false
                if ImageSizes.mayHaveMatch(string) {
                    if let known = verbatim[child] {
                        searchable = known
                    } else {
                        searchable = (children[child] as? Text).map { ImageSizes.isVerbatim($0, source: source) } ?? false
                        verbatim[child] = searchable
                    }
                }
                html += textHTML(string, searchable: searchable)
            case .open(.mark): html += "<mark>"
            case .close(.mark): html += "</mark>"
            case .open(.sup): html += "<sup>"
            case .close(.sup): html += "</sup>"
            case .node(let child) where children[child] is SoftBreak:
                html += softBreak(before: visibleEdge(of: pieces, children: children, from: index - 1, last: true),
                                  after: visibleEdge(of: pieces, children: children, from: index + 1, last: false))
            case .node(let child): html += visit(children[child])
            }
        }
        return html
    }

    /// The children of a block container (the document, a block quote or a list item).
    ///
    /// A GitHub `<details>` has blank lines in it, so its opening tag, its Markdown and its
    /// closing tag are separate children, and a `div` around each would close the element at the
    /// first one (#414). Children from an HTML block that opens a `<details>` to the one that
    /// closes it are written inside one `div.html-block`: each of its HTML blocks bare, each
    /// other child as it would be anywhere else. See `DetailsScanner` for what counts as opening
    /// and closing. A run that never closes, and everything outside a run, renders as before.
    ///
    /// One pass over the children, iterative: nested `<details>` are flat siblings, so a group is
    /// never rendered recursively.
    private mutating func visitBlockChildren(_ markup: any Markup) -> String {
        let children = Array(markup.children)
        if containers, let events = Callouts.events(for: children.map { Callouts.Block($0) }, source: calloutSource) {
            return renderEvents(events)
        }
        guard children.contains(where: { $0 is HTMLBlock }) else {
            var html = ""
            for child in children { html += visit(child) }
            return html
        }
        var depths: [Int] = []
        depths.reserveCapacity(children.count)
        var depth = 0
        for child in children {
            if let block = child as? HTMLBlock { depth = DetailsScanner.depth(after: block.rawHTML, from: depth) }
            depths.append(depth)
        }
        var html = ""
        var groups = DetailsGrouping.groups(depthAfter: depths)[...]
        var index = 0
        while index < children.count {
            guard let group = groups.first, group.lowerBound == index else {
                html += visit(children[index])
                index += 1
                continue
            }
            groups = groups.dropFirst()
            html += "<div class=\"html-block\"\(lineAttribute(children[index]))>"
            for child in children[group] {
                if let block = child as? HTMLBlock {
                    html += neutralizingLinkTags(block.rawHTML)
                } else {
                    html += visit(child)
                }
            }
            html += "</div>\n"
            index = group.upperBound + 1
        }
        return html
    }

    // MARK: Callouts (#135)

    /// The start of a callout or a spoiler, with its title element. The type is a fixed class
    /// string; the only author text is an author title (`titleHTML`). A default title is
    /// empty here: the stylesheet draws it, in the page's language (preview.css, setLabels), so the
    /// HTML never depends on the locale.
    private mutating func calloutOpening(_ opening: Callouts.Opening) -> String {
        switch opening {
        case .callout(let style, let title, let line):
            let heading = title.map { "<p class=\"callout-title callout-title-author\">\(titleHTML($0))</p>\n" }
                ?? "<p class=\"callout-title\"></p>\n"
            return "<div class=\"\(style.classAttribute)\"\(lineAttribute(line: line))>\n" + heading
        case .spoiler(let title, let open, let line):
            // No title: no `<summary>`, the same element as a GitHub `<details>` without one (#300).
            let summary = title.map { "<summary>\(titleHTML($0))</summary>\n" } ?? ""
            return "<details\(lineAttribute(line: line))\(open ? " open" : "")>\n" + summary
        }
    }

    /// The start of an Obsidian foldable callout (#300): a `<details>` with the callout's classes,
    /// its title a `<summary>` with the title's classes, so one set of styles serves both.
    private mutating func foldableOpening(_ style: Callouts.Style, fold: Callouts.Fold, line: Int?) -> String {
        let summary = fold.title.map { "<summary class=\"callout-title callout-title-author\">\(titleHTML($0))</summary>\n" }
            ?? "<summary class=\"callout-title\"></summary>\n"
        return "<details class=\"\(style.classAttribute)\"\(lineAttribute(line: line))\(fold.open ? " open" : "")>\n" + summary
    }

    /// An author's title through the inline path, as a paragraph's text would be written, except
    /// that raw HTML is escaped as text (#300): a title never holds raw HTML.
    private mutating func titleHTML(_ title: Callouts.Title) -> String {
        var html = textHTML(title.lead, searchable: false)
        guard let parent = title.nodes.first?.parent else { return html }
        let saved = escapingInlineHTML
        escapingInlineHTML = true
        defer { escapingInlineHTML = saved }
        html += visitChildren(parent, children: title.nodes)
        return html
    }

    /// The blocks of a container with its markers applied, in one forward pass: an opener writes
    /// its start, a closer its end, and every other block renders as it would anywhere else.
    /// Nested containers are never rendered by recursing; they are the same list, further along.
    ///
    /// A `<details>` run (#414) is grouped within the container it stands in, as `visitBlockChildren`
    /// does for a container without markers.
    private mutating func renderEvents(_ events: [Callouts.Event]) -> String {
        // The `<details>` groups of each frame (the container, then each callout inside it).
        var groupEnd: [Int: Int] = [:]
        var inGroup = Set<Int>()
        struct Frame {
            var entries: [Int] = []
            var depths: [Int] = []
            var depth = 0
        }
        func close(_ frame: Frame) {
            for group in DetailsGrouping.groups(depthAfter: frame.depths) {
                groupEnd[frame.entries[group.lowerBound]] = frame.entries[group.upperBound]
                for entry in frame.entries[group] { inGroup.insert(entry) }
            }
        }
        var frames = [Frame()]
        for (index, event) in events.enumerated() {
            switch event {
            case .content(let block, _):
                if let html = block.node as? HTMLBlock, block.inline == nil {
                    frames[frames.count - 1].depth = DetailsScanner.depth(after: html.rawHTML, from: frames[frames.count - 1].depth)
                }
                frames[frames.count - 1].entries.append(index)
                frames[frames.count - 1].depths.append(frames[frames.count - 1].depth)
            case .open:
                frames.append(Frame())
            case .close:
                close(frames.removeLast())
            }
        }
        close(frames[0])

        var html = ""
        var spoilers: [Bool] = []
        var groupEnds: [Int] = []
        for (index, event) in events.enumerated() {
            if let end = groupEnd[index], case .content(let block, _) = event {
                groupEnds.append(end)
                html += "<div class=\"html-block\"\(lineAttribute(block.node))>"
            }
            switch event {
            case .content(let block, let trim):
                if inGroup.contains(index), let raw = block.node as? HTMLBlock, block.inline == nil {
                    html += neutralizingLinkTags(raw.rawHTML)
                } else {
                    html += contentHTML(block, trim: trim, bare: spoilers.isEmpty)
                }
            case .open(let opening):
                html += calloutOpening(opening)
                if case .spoiler = opening { spoilers.append(true) } else { spoilers.append(false) }
                // Whatever stands in a callout is a block of its own, even in a tight list.
                tightListStack.append(false)
            case .close:
                tightListStack.removeLast()
                html += spoilers.removeLast() ? "</details>\n" : "</div>\n"
            }
            while groupEnds.last == index {
                groupEnds.removeLast()
                html += "</div>\n"
            }
        }
        return html
    }

    /// One block of a container, or the part of a paragraph between two markers.
    private mutating func contentHTML(_ block: Callouts.Block, trim: Callouts.Trim?, bare: Bool) -> String {
        if let trim { trims[trim.position] = trim.keep }
        guard let range = block.inline, let paragraph = block.node as? Paragraph else { return visit(block.node) }
        let children = Array(block.inlines[range])
        return paragraphHTML(paragraph, children: children, line: children.first?.range?.lowerBound.line, mayBeBare: bare)
    }

    private func lineAttribute(_ markup: any Markup) -> String {
        lineAttribute(line: markup.range?.lowerBound.line)
    }

    private func lineAttribute(line: Int?) -> String {
        guard !inNote, let line else { return "" }
        return " data-line=\"\(line + lineOffset)\""
    }

    // MARK: Blocks

    mutating func visitDocument(_ document: Document) -> String {
        let headings = headingNodes(document)
        headingIDs = MarkdownRenderer.headingIDs(forSlugs: headings.map { slugify(slugSource($0.plainText)) })
        tocEntries = headings.map { (min(max($0.level, 1), 6), tocTitle(of: $0)) }
        return visitBlockChildren(document)
    }

    /// Every heading, in the order `visit` meets them. Headings are blocks, so inline nodes
    /// are never descended into.
    private func headingNodes(_ document: Document) -> [Heading] {
        var headings: [Heading] = []
        var stack: [any Markup] = Array(document.children).reversed()
        while let node = stack.popLast() {
            if let heading = node as? Heading {
                headings.append(heading)
                continue
            }
            stack.append(contentsOf: node.children.filter { !($0 is InlineMarkup) }.reversed())
        }
        return headings
    }

    mutating func visitParagraph(_ paragraph: Paragraph) -> String {
        var children = Array(paragraph.children)
        // The last line of a list's last paragraph was a `:::` that closes a container (#135).
        if !trims.isEmpty, let position = Callouts.Position(paragraph), let keep = trims[position] {
            children.removeSubrange(keep...)
        }
        return paragraphHTML(paragraph, children: children, line: paragraph.range?.lowerBound.line, mayBeBare: true)
    }

    /// `paragraph`, or the `children` of it that a container's markers left (#135). A paragraph of
    /// a tight list item is written without its `<p>` when `mayBeBare`.
    private mutating func paragraphHTML(_ paragraph: Paragraph, children: [any Markup], line: Int?, mayBeBare: Bool) -> String {
        if !inNote, !tocRendered, isTOCMarker(children) {
            tocRendered = true
            return tocHTML(lineAttribute: lineAttribute(line: line))
        }
        let inner = embedLinks(children) ?? visitChildren(paragraph, children: children)
        if mayBeBare, tightListStack.last == true, paragraph.parent is ListItem {
            return inner + "\n"
        }
        return "<p\(lineAttribute(line: line))>\(inner)</p>\n"
    }

    /// The links for a paragraph that is nothing but HackMD embed tags, one per line (`HackMDEmbeds`).
    /// Only text and autolinks may be in it: any other markup means it is not a tag line.
    private func embedLinks(_ children: [any Markup]) -> String? {
        // Cheap test first: this runs for every paragraph.
        guard let first = children.first as? Text, first.string.hasPrefix("{%") else { return nil }
        var lines = [""]
        for child in children {
            switch child {
            case let text as Text: lines[lines.count - 1] += text.string
            case let link as Link: lines[lines.count - 1] += link.plainText
            case is SoftBreak, is LineBreak: lines.append("")
            default: return nil
            }
        }
        return HackMDEmbeds.html(forLines: lines)
    }

    /// A paragraph of nothing but `[TOC]`, in any case. Plain text only: a link (`[TOC](x)`, or
    /// `[TOC]` with a definition of that name) or any markup in it is not a marker.
    private func isTOCMarker(_ children: [any Markup]) -> Bool {
        guard children.allSatisfy({ $0 is Text }) else { return false }
        return children.map { ($0 as? Text)?.string ?? "" }.joined().trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "[toc]"
    }

    /// A heading's text for the contents list: code spans without their backticks, images as
    /// their alt text, inline HTML dropped, whitespace collapsed, math as the source written.
    private func tocTitle(of heading: Heading) -> String {
        func text(_ markup: any Markup) -> String {
            switch markup {
            case let text as Text: return text.string
            case let code as InlineCode: return code.code
            case let image as Image: return image.plainText
            case is SoftBreak, is LineBreak: return " "
            case is InlineHTML: return ""
            default: return markup.children.map(text).joined()
            }
        }
        return slugSource(text(heading)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The table of contents for `[TOC]`: a nested list linking to every heading by the `id`
    /// it was given, so the anchors cannot drift from the headings. A level that is skipped
    /// (`#` then `###`) nests one list deeper, not two. Headings with no text are left out.
    /// Returning partway across a skipped level keeps the deeper list and adopts the new level.
    /// Only the first `[TOC]` of a document is expanded, which bounds the output at one list
    /// per document.
    private func tocHTML(lineAttribute: String) -> String {
        var html = "<div class=\"toc\"\(lineAttribute)>\n"
        var levels: [Int] = []
        func open() { if !html.hasSuffix("\n") { html += "\n" }; html += "<ul>\n" }
        for (index, entry) in tocEntries.enumerated() where !entry.title.isEmpty && index < headingIDs.count {
            if levels.isEmpty {
                open()
                levels = [entry.level]
            } else if entry.level > levels[levels.count - 1] {
                open()
                levels.append(entry.level)
            } else {
                while levels.count > 1, levels[levels.count - 2] >= entry.level {
                    html += "</li>\n</ul>\n"
                    levels.removeLast()
                }
                levels[levels.count - 1] = entry.level
                html += "</li>\n"
            }
            html += "<li><a href=\"#\(escapeAttribute(headingIDs[index]))\">\(escapeHTML(entry.title))</a>"
        }
        while !levels.isEmpty {
            html += "</li>\n</ul>\n"
            levels.removeLast()
        }
        return html + "</div>\n"
    }

    mutating func visitHeading(_ heading: Heading) -> String {
        let level = min(max(heading.level, 1), 6)
        let id = headingIndex < headingIDs.count ? headingIDs[headingIndex] : "section-\(headingIndex)"
        headingIndex += 1
        if inNote { return "<h\(level)>\(visitChildren(heading))</h\(level)>\n" }
        return "<h\(level) id=\"\(escapeAttribute(id))\"\(lineAttribute(heading))>\(visitChildren(heading))</h\(level)>\n"
    }

    mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) -> String {
        "<hr\(lineAttribute(thematicBreak))>\n"
    }

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) -> String {
        if let alert = Callouts.alert(in: blockQuote) {
            let events = (containers ? Callouts.events(for: alert.blocks, source: calloutSource) : nil) ?? alert.blocks.map { .content($0, trim: nil) }
            let line = blockQuote.range?.lowerBound.line
            if let fold = alert.fold {
                return foldableOpening(alert.style, fold: fold, line: line) + renderEvents(events) + "</details>\n"
            }
            return calloutOpening(.callout(alert.style, title: nil, line: line))
                + renderEvents(events) + "</div>\n"
        }
        return "<blockquote\(lineAttribute(blockQuote))>\n\(visitBlockChildren(blockQuote))</blockquote>\n"
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) -> String {
        // Before the language is cleaned up: a rewritten `$$` block carries its placeholder in
        // the info string, which the clean-up would strip.
        if MathExtractor.isMathFence(language: codeBlock.language) {
            let tex = math.tex(forMathFence: codeBlock.language, code: codeBlock.code)
            return MarkdownRenderer.mathHTML(tex: tex, display: true, lineAttribute: lineAttribute(codeBlock))
        }
        let language = codeBlock.language?
            .split(whereSeparator: \.isWhitespace).first
            .map(String.init)?
            // HackMD suffixes (`js=`, `js=101`, `js!`, `js=+`) follow the language; none is rendered.
            .prefix { $0 != "=" && $0 != "!" }
            .filter { $0.isLetter || $0.isNumber || "_+#.-".contains($0) } ?? ""

        if language.lowercased() == "mermaid" {
            // The HTML parser drops a line break right after `<pre>`, and the diagram's error lines
            // are counted from its first line, so a leading blank line is written twice.
            let first = codeBlock.code.unicodeScalars.first
            let guardBreak = first == "\n" || first == "\r" ? "\n" : ""
            return "<div class=\"mermaid-block\"\(lineAttribute(codeBlock))><pre class=\"mermaid-source\">\(guardBreak)\(escapeHTML(codeBlock.code))</pre></div>\n"
        }
        let classAttribute = language.isEmpty ? "" : " class=\"language-\(escapeAttribute(language))\""
        return "<pre\(lineAttribute(codeBlock))><code\(classAttribute)>\(escapeHTML(codeBlock.code))</code></pre>\n"
    }

    mutating func visitHTMLBlock(_ html: HTMLBlock) -> String {
        "<div class=\"html-block\"\(lineAttribute(html))>\(neutralizingLinkTags(html.rawHTML))</div>\n"
    }

    mutating func visitUnorderedList(_ list: UnorderedList) -> String {
        tightListStack.append(!isLoose(list))
        defer { tightListStack.removeLast() }
        let taskClass = list.listItems.contains { $0.checkbox != nil } ? " class=\"contains-task-list\"" : ""
        return "<ul\(taskClass)\(lineAttribute(list))>\n\(visitChildren(list))</ul>\n"
    }

    mutating func visitOrderedList(_ list: OrderedList) -> String {
        tightListStack.append(!isLoose(list))
        defer { tightListStack.removeLast() }
        let taskClass = list.listItems.contains { $0.checkbox != nil } ? " class=\"contains-task-list\"" : ""
        let start = list.startIndex == 1 ? "" : " start=\"\(list.startIndex)\""
        return "<ol\(taskClass)\(start)\(lineAttribute(list))>\n\(visitChildren(list))</ol>\n"
    }

    mutating func visitListItem(_ listItem: ListItem) -> String {
        guard let checkbox = listItem.checkbox else {
            return "<li\(lineAttribute(listItem))>\(visitBlockChildren(listItem))</li>\n"
        }
        let checked = checkbox == .checked ? " checked" : ""
        return "<li class=\"task-list-item\"\(lineAttribute(listItem))><input type=\"checkbox\" disabled\(checked)> \(visitBlockChildren(listItem))</li>\n"
    }

    mutating func visitTable(_ table: Table) -> String {
        let alignments = table.columnAlignments
        var html = "<table\(lineAttribute(table))>\n<thead>\n<tr\(lineAttribute(table.head))>"
        for (index, cell) in table.head.cells.enumerated() {
            html += "<th\(alignAttribute(alignments, index))>\(visitChildren(cell))</th>"
        }
        html += "</tr>\n</thead>\n"
        let rows = Array(table.body.rows)
        if !rows.isEmpty {
            html += "<tbody>\n"
            for row in rows {
                html += "<tr\(lineAttribute(row))>"
                for (index, cell) in row.cells.enumerated() {
                    html += "<td\(alignAttribute(alignments, index))>\(visitChildren(cell))</td>"
                }
                html += "</tr>\n"
            }
            html += "</tbody>\n"
        }
        return html + "</table>\n"
    }

    // MARK: Inlines

    /// Text is the only place a math placeholder is ever expanded: not in a link destination
    /// or title, not in an image's alt text, not in raw HTML, not in a heading slug. Anything
    /// that looks like a placeholder but isn't one of this render's comes back as text and is
    /// escaped like the rest.
    mutating func visitText(_ text: Text) -> String {
        textHTML(text.string, searchable: ImageSizes.mayHaveMatch(text.string) && ImageSizes.isVerbatim(text, source: source))
    }

    /// `string`, a `Text` node's text or a piece of it, with any HackMD-sized image in it written
    /// as an `<img>` (#131, `ImageSizes`) when `searchable` (its node's source is verbatim), and
    /// the rest rendered as text.
    private func textHTML(_ string: String, searchable: Bool) -> String {
        guard searchable else { return renderedText(string) }
        let matches = ImageSizes.matches(in: string)
        guard !matches.isEmpty else { return renderedText(string) }
        let bytes = Array(string.utf8)
        var html = ""
        var copied = 0
        for match in matches {
            html += renderedText(String(decoding: bytes[copied..<match.range.lowerBound], as: UTF8.self))
            html += sizedImageHTML(match)
            copied = match.range.upperBound
        }
        return html + renderedText(String(decoding: bytes[copied...], as: UTF8.self))
    }

    /// The `<img>` for a sized image, under the same source policy as `visitImage`.
    private func sizedImageHTML(_ match: ImageSizes.Match) -> String {
        let source = sanitizedURL(options.resolveImageSource(match.source), allowData: true)
        let width = match.width.map { " width=\"\($0)\"" } ?? ""
        let height = match.height.map { " height=\"\($0)\"" } ?? ""
        return "<img src=\"\(escapeAttribute(source))\" alt=\"\(escapeAttribute(match.alt))\"\(width)\(height)>"
    }

    private func renderedText(_ string: String) -> String {
        guard math.expressionCount > 0 else { return textWithFootnotes(string) }
        var html = ""
        for segment in math.segments(in: string) {
            switch segment {
            case .text(let string):
                html += textWithFootnotes(string)
            case .math(let tex, let display):
                html += MarkdownRenderer.mathHTML(tex: tex, display: display, lineAttribute: nil)
            }
        }
        return html
    }

    /// Escaped text with this render's footnote references expanded (#44). A placeholder that
    /// isn't one of this render's comes back as text, escaped like the rest.
    private func textWithFootnotes(_ string: String) -> String {
        guard !footnotes.references.isEmpty else { return escapeHTML(string) }
        var html = ""
        for segment in footnotes.segments(in: string) {
            switch segment {
            case .text(let text):
                html += escapeHTML(text)
            case .reference(let number, let occurrence):
                // Unique everywhere: each note is rendered once, and each reference is the k-th of its note.
                let id = occurrence == 1 ? "fnref:\(number)" : "fnref:\(number):\(occurrence)"
                html += "<sup class=\"footnote-ref\"><a href=\"#fn:\(number)\" id=\"\(id)\">\(number)</a></sup>"
            }
        }
        return html
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) -> String {
        "<em>\(visitChildren(emphasis))</em>"
    }

    mutating func visitStrong(_ strong: Strong) -> String {
        "<strong>\(visitChildren(strong))</strong>"
    }

    /// cmark-gfm's strikethrough also takes one tilde, which HackMD writes as `~sub~` (#133).
    /// `~~` stays `<del>`, and so does anything the source doesn't clearly show as one tilde.
    mutating func visitStrikethrough(_ strikethrough: Strikethrough) -> String {
        let tag = source.isSingleTilde(strikethrough) ? "sub" : "del"
        return "<\(tag)>\(visitChildren(strikethrough))</\(tag)>"
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) -> String {
        "<code>\(escapeHTML(inlineCode.code))</code>"
    }

    mutating func visitInlineHTML(_ inlineHTML: InlineHTML) -> String {
        escapingInlineHTML ? escapeHTML(inlineHTML.rawHTML) : neutralizingLinkTags(inlineHTML.rawHTML)
    }

    /// Reached only for a soft break outside any container's children; `visitInline` decides the
    /// ones inside, where the neighbouring characters are known.
    mutating func visitSoftBreak(_ softBreak: SoftBreak) -> String {
        options.softBreaksAsLineBreaks ? "<br>\n" : "\n"
    }

    mutating func visitLineBreak(_ lineBreak: LineBreak) -> String {
        "<br>\n"
    }

    mutating func visitLink(_ link: Link) -> String {
        let href = sanitizedURL(link.destination ?? "", allowData: false)
        let title = link.title.map { " title=\"\(escapeAttribute($0))\"" } ?? ""
        return "<a href=\"\(escapeAttribute(href))\"\(title)>\(visitChildren(link))</a>"
    }

    mutating func visitSymbolLink(_ symbolLink: SymbolLink) -> String {
        "<code>\(escapeHTML(symbolLink.destination ?? ""))</code>"
    }

    mutating func visitImage(_ image: Image) -> String {
        let source = sanitizedURL(options.resolveImageSource(image.source ?? ""), allowData: true)
        let title = image.title.map { " title=\"\(escapeAttribute($0))\"" } ?? ""
        return "<img src=\"\(escapeAttribute(source))\" alt=\"\(escapeAttribute(image.plainText))\"\(title)>"
    }

    // MARK: Helpers

    private func isLoose(_ list: some ListItemContainer) -> Bool {
        var previousEnd: Int?
        for item in list.listItems {
            guard let range = item.range else { continue }
            if let previousEnd, range.lowerBound.line > previousEnd + 1 { return true }
            var childEnd: Int?
            for child in item.children {
                guard let childRange = child.range else { continue }
                if let childEnd, childRange.lowerBound.line > childEnd + 1 { return true }
                childEnd = childRange.upperBound.line
            }
            // An item's own range swallows trailing blank lines, so measure from its content.
            previousEnd = childEnd ?? range.upperBound.line
        }
        return false
    }

    private func alignAttribute(_ alignments: [Table.ColumnAlignment?], _ index: Int) -> String {
        guard index < alignments.count, let alignment = alignments[index] else { return "" }
        switch alignment {
        case .left: return " style=\"text-align:left\""
        case .center: return " style=\"text-align:center\""
        case .right: return " style=\"text-align:right\""
        }
    }

    /// A heading's text as the document has it, for the slug: every placeholder of this render
    /// written back as the delimiters and TeX it stands for (`$a$`, `$$x^2$$`).
    ///
    /// Two things have to hold at once. The `id` must not move between renders, and a
    /// placeholder carries a per-render nonce, so slugging the placeholder itself would give a
    /// heading with math in it a different `id` on every keystroke — a moving anchor, and a
    /// block the preview's diff could never match. And the `id` must be the one the heading had
    /// before math existed, because that is what the links already written to it use. Writing
    /// the source back satisfies both: it never holds the nonce, and `slugify` reads it exactly
    /// as it read the same characters when nothing was extracted. Dropping the math instead
    /// would satisfy only the first, and would leave `## $a$` with no `id` at all.
    ///
    /// This is not the expansion S5-2 keeps to `visitText`: no TeX reaches the page, and the
    /// result only ever passes through `slugify`, which keeps letters, digits, `-` and `_` and
    /// drops everything else — the delimiters, and the U+E000/U+E001 of any placeholder that
    /// isn't this render's and so comes back as text.
    private func slugSource(_ text: String) -> String {
        let text = footnotes.sourceBack(text)
        guard math.expressionCount > 0 else { return text }
        return math.segments(in: text).reduce(into: "") { result, segment in
            switch segment {
            case .text(let string):
                result += string
            case .math(let tex, let display):
                let delimiter = display ? "$$" : "$"
                result += delimiter + tex + delimiter
            }
        }
    }
}

extension MarkdownRenderer {
    /// Heading `id`s for headings whose own slugs are `slugs`, in document order (#14).
    ///
    /// Before this, a repeated slug was numbered `base-1`, `base-2`, … with no check, so a
    /// heading with nothing to slug got `""` (then `-1`, …) and a numbered repeat could equal
    /// another heading's own slug. The rule keeps every `id` a link can already point at:
    /// **a heading with a real slug gets the `id` it had before, unless that `id` was shared.**
    /// Three passes:
    /// 1. A real-slug heading whose previous `id` was unique keeps it.
    /// 2. Where one previous `id` was shared, the heading whose own slug it is keeps it, and
    ///    every other repeat takes the next number of its own slug, in document order, that no
    ///    heading has as its slug and nobody has been given.
    /// 3. Only then does a heading with nothing to slug (`# $$`, `# !!!`) take the next free
    ///    `section`, `section-1`, …, as in Pandoc, rather than an empty `id`.
    /// No two headings share an `id`, and none is empty.
    static func headingIDs(forSlugs slugs: [String]) -> [String] {
        // What each heading was given before: its slug, numbered by occurrence, unchecked.
        var occurrences: [String: Int] = [:]
        let previous = slugs.map { slug -> String in
            let count = occurrences[slug, default: 0]
            occurrences[slug] = count + 1
            return count == 0 ? slug : "\(slug)-\(count)"
        }
        var previousCount: [String: Int] = [:]
        for id in previous { previousCount[id, default: 0] += 1 }
        let owned = Set(slugs.filter { !$0.isEmpty })
        var owner: [String: Int] = [:]
        for (index, slug) in slugs.enumerated() where !slug.isEmpty && owner[slug] == nil { owner[slug] = index }

        var ids = [String?](repeating: nil, count: slugs.count)
        var used = Set<String>()
        var nextNumber: [String: Int] = [:]
        func give(_ index: Int, _ id: String) {
            ids[index] = id
            used.insert(id)
        }
        /// `base` (when `start` is 0) or `base-N`, the first that nobody has been given and
        /// that no heading has as its own slug.
        func nextFree(_ base: String, from start: Int) -> String {
            var count = nextNumber[base, default: start]
            var id = count == 0 ? base : "\(base)-\(count)"
            while used.contains(id) || owned.contains(id) {
                count += 1
                id = "\(base)-\(count)"
            }
            nextNumber[base] = count + 1
            return id
        }

        // 1. Unique before: kept.
        for index in slugs.indices where !slugs[index].isEmpty && previousCount[previous[index]] == 1 {
            give(index, previous[index])
        }
        // 2. Shared before: the owner of that slug keeps it; other repeats take their next number.
        for index in slugs.indices where !slugs[index].isEmpty && ids[index] == nil {
            let slug = slugs[index]
            give(index, owner[slug] == index && !used.contains(slug) ? slug : nextFree(slug, from: 1))
        }
        // 3. Nothing to slug: the next free `section…`.
        for index in slugs.indices where slugs[index].isEmpty {
            give(index, nextFree("section", from: 0))
        }
        return ids.map { id in
            guard let id else { preconditionFailure("Every heading is given an ID by one of the passes above") }
            return id
        }
    }
}

// MARK: - Escaping

func slugify(_ text: String) -> String {
    var slug = ""
    for character in text.lowercased() {
        if character.isLetter || character.isNumber || character == "-" || character == "_" {
            slug.append(character)
        } else if character == " " {
            slug.append("-")
        }
    }
    return slug
}

// The escapers and the URL check below work on UTF-8 bytes or Unicode scalars, never on
// `Character`s. A `Character` is a grapheme cluster, which can hold an ASCII-significant
// character together with its neighbour: a Prepend scalar before it (`\u{600}<`) or a combining
// mark, ZWJ or variation selector after it (`>\u{301}`). A `Character` comparison doesn't see
// the `<` in such a cluster, yet the HTML tokenizer does.

/// Escapes `&`, `<` and `>` for HTML text.
package func escapeHTML(_ string: String) -> String {
    escapeMarkupBytes(string, quotes: false)
}

/// Escapes `&`, `<`, `>`, `"` and `'` for a quoted attribute value.
package func escapeAttribute(_ string: String) -> String {
    escapeMarkupBytes(string, quotes: true)
}

/// One pass over the UTF-8 bytes. The entity spellings are the ones the renderer has always used.
private func escapeMarkupBytes(_ string: String, quotes: Bool) -> String {
    func needsEscape(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "&"), UInt8(ascii: "<"), UInt8(ascii: ">"): true
        case UInt8(ascii: "\""), UInt8(ascii: "'"): quotes
        default: false
        }
    }
    let source = string.utf8
    guard source.contains(where: needsEscape) else { return string }
    var escaped: [UInt8] = []
    escaped.reserveCapacity(source.count + 16)
    for byte in source {
        switch byte {
        case UInt8(ascii: "&"): escaped += "&amp;".utf8
        case UInt8(ascii: "<"): escaped += "&lt;".utf8
        case UInt8(ascii: ">"): escaped += "&gt;".utf8
        case UInt8(ascii: "\"") where quotes: escaped += "&quot;".utf8
        case UInt8(ascii: "'") where quotes: escaped += "&#39;".utf8
        default: escaped.append(byte)
        }
    }
    // Only ASCII bytes were replaced, and only with ASCII, so this is still valid UTF-8.
    return String(decoding: escaped, as: UTF8.self)
}

/// Allows relative URLs and a short list of schemes; everything else becomes "#".
/// Tabs and newlines are removed first, as browsers do when parsing URLs.
///
/// The scheme is read as a browser reads it: up to the first `:` scalar, and only if it is an
/// ASCII scheme name. Anything else before a colon (other than a relative path) becomes "#".
package func sanitizedURL(_ url: String, allowData: Bool) -> String {
    let cleaned = String(url.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        .trimmingCharacters(in: .whitespaces)
    let scalars = cleaned.unicodeScalars
    guard let colon = scalars.firstIndex(of: ":") else { return cleaned }
    let prefix = scalars[..<colon]
    // A "scheme" containing '/', '?' or '#' is really a relative path.
    if prefix.contains(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { return cleaned }
    guard let scheme = asciiURLScheme(prefix) else { return "#" }
    switch scheme {
    case "http", "https", "mailto", DocumentAssetSchemeHandler.scheme:
        return cleaned
    case "data":
        let allowed = allowData
            && asciiCaseInsensitiveHasPrefix(cleaned.utf8, "data:image/")
            && !asciiCaseInsensitiveHasPrefix(cleaned.utf8, "data:image/svg")
        return allowed ? cleaned : "#"
    default:
        return "#"
    }
}

// MARK: - Line index

/// UTF-16 offsets of line starts, for mapping between text positions and source lines.
public struct LineIndex: Sendable {
    public private(set) var lineStarts: [Int]

    public init(_ string: String) {
        var starts = [0]
        var offset = 0
        for unit in string.utf16 {
            offset += 1
            if unit == 0x0A { starts.append(offset) }
        }
        lineStarts = starts
    }

    public var lineCount: Int { lineStarts.count }

    /// 1-based line containing a UTF-16 offset.
    public func line(containing offset: Int) -> Int {
        var low = 0, high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low + 1
    }

    /// UTF-16 offset where a 1-based line starts (clamped to the document).
    public func offset(ofLine line: Int) -> Int {
        lineStarts[min(max(line, 1), lineStarts.count) - 1]
    }
}
