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

    /// One top-level HTML unit produced in block mode, its lines `LinePlaceholder`s relative to `startLine`.
    struct RenderedUnit: Sendable {
        let kind: BlockModel.Kind
        let startLine: Int?
        let html: String
    }

    /// Block-mode render output consumed by `BlockModel`.
    struct BlockRenderResult: Sendable {
        let units: [RenderedUnit]
        let fallback: FallbackReason?
        let language: String?
    }

    /// Renders `markdown` into top-level units whose line attributes are relative placeholders.
    static func renderUnits(_ markdown: String, options: Options = Options()) -> BlockRenderResult {
        if let maxBytes = options.parseLimits.maxBytes, markdown.utf8.count > maxBytes {
            let unit = RenderedUnit(kind: .sourceFallback, startLine: 1, html: sourceFallbackHTML(markdown, relativeLine: true))
            return BlockRenderResult(units: [unit], fallback: .tooLarge, language: nil)
        }
        let (units, fallback) = renderSplitUnits(markdown, options: options)
        return BlockRenderResult(units: units, fallback: fallback, language: ContentLanguage.detect(markdown: markdown))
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
        renderSplit(markdown, options: options, blockMode: false, html: { $0.html }, render: { outcome, split in
            renderResult(outcome, split: split, options: options)
        })
    }

    /// The same, collecting top-level units in block mode.
    private static func renderSplitUnits(_ markdown: String, options: Options) -> (units: [RenderedUnit], fallback: FallbackReason?) {
        renderSplit(markdown, options: options, blockMode: true, html: { $0.units.map(\.html).joined() }, render: { outcome, split in
            renderBlockResult(outcome, split: split, options: options)
        })
    }

    /// The guards against leaked placeholders, shared by both modes. `html` is the page that
    /// `render`'s output stands for.
    private static func renderSplit<Output: Sendable>(
        _ markdown: String,
        options: Options,
        blockMode: Bool,
        html: (Output) -> String,
        render: @escaping @Sendable (ParseOutcome, SplitSource) -> Output
    ) -> Output {
        var extractMath = true
        var extractFootnotes = true
        while true {
            let split = SplitSource(markdown, options: options, extractMath: extractMath, extractFootnotes: extractFootnotes,
                                    relativeLine: blockMode)
            let result = MarkdownParsing.withDocument(split.parsedBody, options: options.parseLimits, reuseInSession: true) { outcome in
                render(outcome, split)
            }
            let page = html(result)
            // Defence in depth (#187): a placeholder the parse split apart is never expanded, so its
            // pieces would reach the page, different on every render (the nonce is random). When this
            // extraction made placeholders and more placeholder scalars came out than went in, render
            // again with the math left as source text. Costs nothing for a document without math.
            // A leak is a piece of this extraction's random nonce in the output (a placeholder cut
            // short keeps most of it; 8 hex digits cannot occur by chance), or more scalars than the
            // whole source holds (front matter included, as the page renders it).
            let nonce = split.math.nonce
            if extractMath, split.math.expressionCount > 0,
               page.contains(nonce.prefix(8)) || page.contains(nonce.suffix(8))
                || placeholderScalarCount(page) > placeholderScalarCount(markdown) {
                extractMath = false
                continue
            }
            // The same for footnote references (#159): one that ends up where text is not expanded
            // (inside code, say) would show U+E002 ... U+E003 and the nonce. Render again with the
            // footnotes left as the source text they are to a parser that has none (a definition
            // is escaped so that it is not read as a link reference definition).
            if extractFootnotes, leaks(split.footnotes, in: page) {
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
        /// The 1-based start line of the front matter, or nil when there is none.
        let frontMatterStartLine: Int?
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

        init(_ markdown: String, options: Options, extractMath: Bool = true, extractFootnotes: Bool = true, relativeLine: Bool = false) {
            let (frontMatter, body, offset) = FrontMatter.split(markdown)
            if let frontMatter {
                frontMatterHTML = MarkdownRenderer.frontMatterHTML(frontMatter, label: options.frontMatterLabel, relativeLine: relativeLine)
                frontMatterStartLine = frontMatter.lineRange.lowerBound
                self.body = String(body)
            } else {
                frontMatterHTML = ""
                frontMatterStartLine = nil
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

    private static func renderBlockResult(_ outcome: ParseOutcome, split: SplitSource, options: Options) -> (units: [RenderedUnit], fallback: FallbackReason?) {
        var units: [RenderedUnit] = []
        if let startLine = split.frontMatterStartLine {
            units.append(RenderedUnit(kind: .frontMatter, startLine: startLine, html: split.frontMatterHTML))
        }
        switch outcome {
        case .document(let document):
            let escapes = EscapeMap(source: split.parsedBody, document: document, limits: options.parseLimits)
            var visitor = HTMLVisitor(options: options, lineOffset: split.bodyLineOffset, math: split.math, footnotes: split.footnotes,
                                      source: split.parsedBody, escapes: escapes, blockMode: true)
            _ = visitor.visit(document)
            units.append(contentsOf: visitor.units)
            let footnotes = footnotesHTML(split, options: options)
            if !footnotes.isEmpty {
                units.append(RenderedUnit(kind: .footnotes, startLine: nil, html: footnotes))
            }
            return (units, nil)
        case .tooDeep(let depth):
            return sourceFallbackUnits(units, split: split, reason: .tooDeep(depth: depth))
        case .tooLarge:
            return sourceFallbackUnits(units, split: split, reason: .tooLarge)
        case .tooComplex:
            return sourceFallbackUnits(units, split: split, reason: .tooComplex)
        }
    }

    private static func sourceFallbackUnits(
        _ prefixUnits: [RenderedUnit],
        split: SplitSource,
        reason: FallbackReason
    ) -> (units: [RenderedUnit], fallback: FallbackReason?) {
        var units = prefixUnits
        let startLine = split.bodyLineOffset + 1
        units.append(RenderedUnit(kind: .sourceFallback, startLine: startLine, html: sourceFallbackHTML(split.body, firstLine: startLine, relativeLine: true)))
        return (units, reason)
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
        let rendered = MarkdownParsing.withDocument(markdown, options: options.parseLimits, reuseInSession: true) { outcome -> String in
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

    static func sourceFallbackHTML(_ source: String, firstLine: Int = 1, relativeLine: Bool = false) -> String {
        let line = relativeLine ? LinePlaceholder.attribute(0) : " data-line=\"\(firstLine)\""
        return #"<pre class="source-fallback""# + line + ">" + escapeHTML(source) + "</pre>"
    }

    /// `<details class="front-matter" data-line="1"><summary>label</summary>`, then a table
    /// of the pairs or a `<pre>` of the inner lines, then `</details>`. Everything taken from
    /// the document or the label is escaped text: no links, no markup, no attributes.
    static func frontMatterHTML(_ frontMatter: FrontMatter, label: String, relativeLine: Bool = false) -> String {
        let line = relativeLine ? LinePlaceholder.attribute(0) : " data-line=\"\(frontMatter.lineRange.lowerBound)\""
        var html = #"<details class="front-matter""# + line + "><summary>" + frontMatterText(label) + "</summary>"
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
