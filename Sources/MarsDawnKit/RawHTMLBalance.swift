import Foundation

/// Checks whether a rendered block's HTML fragment is self-contained under a strict allow-list:
/// parsing `html` as an HTML fragment leaves the HTML parser in its exact initial state, so that
/// `parse(html + rest) == parse(html) + parse(rest)`.
///
/// The preview's block-level patch inserts each block through its own `<template>`, which
/// closes any open element at the block's boundary. Any markup that relies on implied end tags,
/// foster parenting, the adoption agency, foreign content, raw-text modes, or elements outside
/// the allow-list (such as `svg`, `math`, `noscript`, `form`, `script`, `style`, `textarea`,
/// `title`, `template`, or unknown elements) is rejected, and `BlockModel` marks the document
/// for a whole-document update instead of patching individual blocks.
///
/// Also rejects unterminated constructs and anything that would swallow a `LinePlaceholder`
/// (U+0000) into a comment or attribute value. The only `<!` or `<?` markup accepted is a
/// `<!-- -->` comment: WebKit drops a short declaration such as `<!d>` at the end of a fragment
/// but keeps it as a comment when more content follows.
///
/// Iterative, one forward pass over UTF-8 bytes, linear time (in the style of `DetailsScanner`).
enum RawHTMLBalance {
    /// Returns `true` only if `html` consists solely of allow-listed, properly nested markup that
    /// closes every element it opens and leaves the HTML parser in its initial state.
    static func isSelfContained(_ html: String) -> Bool {
        var copy = html
        return copy.withUTF8 { scan($0) }
    }

    private static let allowedElements: Set<[UInt8]> = Set(([
        "a", "abbr", "area", "article", "aside", "audio",
        "b", "bdi", "bdo", "big", "blockquote", "br",
        "caption", "center", "cite", "code", "col", "colgroup",
        "data", "del", "details", "dfn", "div", "dl", "dt", "dd",
        "em", "figcaption", "figure", "font", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr",
        "i", "img", "input", "ins", "kbd", "li",
        "main", "mark", "nav", "ol", "p", "picture", "pre", "q",
        "rp", "rt", "ruby", "s", "samp", "section", "small", "source",
        "span", "strike", "strong", "sub", "summary", "sup",
        "table", "tbody", "td", "tfoot", "th", "thead", "time", "tr", "track", "tt",
        "u", "ul", "var", "video", "wbr",
        ContentLanguage.markerElement,
    ] + neutralizedRawHTMLTags.map { "x-md-\($0)" }).map { Array($0.utf8) })

    private static let voidElements: Set<[UInt8]> = Set([
        "area", "br", "col", "hr", "img", "input", "source", "track", "wbr",
    ].map { Array($0.utf8) })

    /// Start tags that implicitly close an open `<p>` element in HTML.
    private static let closesParagraph: Set<[UInt8]> = Set([
        "address", "article", "aside", "blockquote", "center", "details", "div",
        "dl", "dt", "dd", "figcaption", "figure", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6",
        "header", "hr", "li", "main", "nav", "ol", "p", "pre",
        "section", "summary", "table", "ul",
    ].map { Array($0.utf8) })

    private static let headings: Set<[UInt8]> = Set([
        "h1", "h2", "h3", "h4", "h5", "h6",
    ].map { Array($0.utf8) })

    private static let tableDirectChildren: Set<[UInt8]> = Set([
        "caption", "colgroup", "thead", "tbody", "tfoot",
    ].map { Array($0.utf8) })

    private static let tableSections: Set<[UInt8]> = Set([
        "thead", "tbody", "tfoot",
    ].map { Array($0.utf8) })

    /// Table container elements whose direct children are strictly constrained and where
    /// non-whitespace text would be foster-parented or end the element.
    private static let tableStructureElements: Set<[UInt8]> = Set([
        "table", "thead", "tbody", "tfoot", "tr", "colgroup",
    ].map { Array($0.utf8) })

    private static let paragraph = Array("p".utf8)
    private static let anchor = Array("a".utf8)
    private static let ul = Array("ul".utf8)
    private static let ol = Array("ol".utf8)
    private static let li = Array("li".utf8)
    private static let dl = Array("dl".utf8)
    private static let dt = Array("dt".utf8)
    private static let dd = Array("dd".utf8)
    private static let ruby = Array("ruby".utf8)
    private static let rt = Array("rt".utf8)
    private static let rp = Array("rp".utf8)
    private static let table = Array("table".utf8)
    private static let colgroup = Array("colgroup".utf8)
    private static let col = Array("col".utf8)
    private static let tr = Array("tr".utf8)
    private static let td = Array("td".utf8)
    private static let th = Array("th".utf8)
    private static let lessThan = UInt8(ascii: "<")
    private static let greaterThan = UInt8(ascii: ">")
    private static let slash = UInt8(ascii: "/")
    private static let bang = UInt8(ascii: "!")
    private static let question = UInt8(ascii: "?")
    private static let dash = UInt8(ascii: "-")
    private static let equals = UInt8(ascii: "=")
    private static let singleQuote = UInt8(ascii: "'")
    private static let doubleQuote = UInt8(ascii: "\"")
    private static let carriageReturn = UInt8(ascii: "\r")

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D || byte == 0x20
    }

    /// The open elements, with counts of ancestor states checked at every tag, so deep nesting
    /// stays linear.
    private struct OpenElements {
        private var names: [[UInt8]] = []
        private(set) var paragraphDepth = 0
        private(set) var headingDepth = 0
        private(set) var anchorDepth = 0
        private(set) var inTableStructure = false

        var isEmpty: Bool { names.isEmpty }
        var innermost: [UInt8]? { names.last }

        mutating func push(_ name: [UInt8]) {
            names.append(name)
            count(name, 1)
            inTableStructure = RawHTMLBalance.tableStructureElements.contains(name)
        }

        /// Closes the innermost element, or returns false if it is not `name`.
        mutating func pop(_ name: [UInt8]) -> Bool {
            guard names.popLast() == name else { return false }
            count(name, -1)
            inTableStructure = names.last.map { RawHTMLBalance.tableStructureElements.contains($0) } ?? false
            return true
        }

        private mutating func count(_ name: [UInt8], _ step: Int) {
            if name == RawHTMLBalance.paragraph { paragraphDepth += step }
            if RawHTMLBalance.headings.contains(name) { headingDepth += step }
            if name == RawHTMLBalance.anchor { anchorDepth += step }
        }
    }

    private static func scan(_ b: UnsafeBufferPointer<UInt8>) -> Bool {
        var open = OpenElements()
        let n = b.count
        var i = 0
        while i < n {
            if b[i] != lessThan {
                if open.inTableStructure, !isSpace(b[i]) { return false }
                i += 1
                continue
            }
            let next = i + 1
            guard next < n else { break }
            guard let after = scanAfterLessThan(b, at: next, open: &open) else { return false }
            i = after
        }
        // A final CR would merge with a following LF into one line break.
        return open.isEmpty && b.last != carriageReturn
    }

    private static func scanAfterLessThan(
        _ b: UnsafeBufferPointer<UInt8>,
        at next: Int,
        open: inout OpenElements
    ) -> Int? {
        let c = b[next]
        if c == bang { return scanComment(b, from: next + 1) }
        if c == question { return nil }
        if c == slash { return scanEndTag(b, from: next + 1, open: &open) }
        if isLetter(c) { return scanStartTag(b, from: next, open: &open) }
        return open.inTableStructure ? nil : next
    }

    /// Scans after `<!`, accepting only a comment.
    private static func scanComment(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        guard start + 1 < b.count, b[start] == dash, b[start + 1] == dash else { return nil }
        return endOfComment(b, from: start + 2)
    }

    /// Scans a start tag whose name starts at `nameStart`.
    private static func scanStartTag(
        _ b: UnsafeBufferPointer<UInt8>,
        from nameStart: Int,
        open: inout OpenElements
    ) -> Int? {
        let nameEnd = endOfName(b, from: nameStart)
        guard let tag = parseTagEnd(b, from: nameEnd) else { return nil }
        let name = lowercasedName(b, nameStart, nameEnd)
        guard isAllowedStartTag(name, in: open) else { return nil }
        if voidElements.contains(name) { return tag.end }
        if tag.selfClosing { return nil }
        open.push(name)
        return tag.end
    }

    private static func isAllowedStartTag(_ name: [UInt8], in open: OpenElements) -> Bool {
        guard allowedElements.contains(name) else { return false }
        if open.paragraphDepth > 0, closesParagraph.contains(name) { return false }
        if open.headingDepth > 0, headings.contains(name) { return false }
        if open.anchorDepth > 0, name == anchor { return false }
        return hasAllowedParent(name, parent: open.innermost)
    }

    private static func hasAllowedParent(_ name: [UInt8], parent: [UInt8]?) -> Bool {
        if let parent {
            if parent == table { return tableDirectChildren.contains(name) }
            if tableSections.contains(parent) { return name == tr }
            if parent == tr { return name == td || name == th }
            if parent == colgroup { return name == col }
        }
        if name == li { return parent == ul || parent == ol }
        if name == dt || name == dd { return parent == dl }
        if name == rt || name == rp { return parent == ruby }
        if tableDirectChildren.contains(name) { return false }
        if name == tr || name == td || name == th || name == col { return false }
        return true
    }

    /// Scans an end tag starting right after `</`, verifying it closes the innermost element.
    private static func scanEndTag(
        _ b: UnsafeBufferPointer<UInt8>,
        from nameStart: Int,
        open: inout OpenElements
    ) -> Int? {
        guard nameStart < b.count, isLetter(b[nameStart]) else { return nil }
        let nameEnd = endOfName(b, from: nameStart)
        guard let tag = parseTagEnd(b, from: nameEnd) else { return nil }
        return open.pop(lowercasedName(b, nameStart, nameEnd)) ? tag.end : nil
    }

    private static func endOfName(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        var j = start
        while j < b.count, !isSpace(b[j]), b[j] != slash, b[j] != greaterThan { j += 1 }
        return j
    }

    private static func lowercasedName(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> [UInt8] {
        var name: [UInt8] = []
        name.reserveCapacity(end - start)
        var j = start
        while j < end {
            name.append(asciiLowercased(b[j]))
            j += 1
        }
        return name
    }

    /// The index after a comment whose `<!--` ends just before `start`, or `nil` if unterminated
    /// or containing NUL.
    private static func endOfComment(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let n = b.count
        if start < n, b[start] == greaterThan { return start + 1 }
        if start + 1 < n, b[start] == dash, b[start + 1] == greaterThan { return start + 2 }
        var j = start
        while j + 2 < n {
            if b[j] == 0 { return nil }
            if b[j] == dash, b[j + 1] == dash {
                if b[j + 2] == greaterThan { return j + 3 }
                if b[j + 2] == bang, j + 3 < n, b[j + 3] == greaterThan { return j + 4 }
            }
            j += 1
        }
        return nil
    }

    /// Parses attributes and the closing `>` of a tag whose name ends just before `start`.
    /// Returns `nil` if the tag or any attribute value is unterminated or contains NUL.
    private static func parseTagEnd(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> (end: Int, selfClosing: Bool)? {
        let n = b.count
        var j = start
        while j < n {
            let ch = b[j]
            if ch == greaterThan { return (j + 1, false) }
            // A `<` inside a tag means an unfinished tag swallowed the next one.
            if ch == lessThan { return nil }
            if isSpace(ch) {
                j += 1
                continue
            }
            if ch == slash {
                j += 1
                if j < n, b[j] == greaterThan { return (j + 1, true) }
                continue
            }
            guard let next = skipAttribute(b, from: j) else { return nil }
            j = next
        }
        return nil
    }

    /// Advances past one attribute starting at `start`, leaving the index at the next attribute
    /// or the tag's closing `>`. Returns `nil` on unterminated constructs or NUL in a value.
    private static func skipAttribute(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let n = b.count
        // Attribute name; its first byte may be `=` or a quote, matching the HTML tokenizer.
        var j = start + 1
        while j < n, !isSpace(b[j]), b[j] != slash, b[j] != greaterThan, b[j] != equals { j += 1 }
        while j < n, isSpace(b[j]) { j += 1 }
        guard j < n, b[j] == equals else { return j }
        j += 1
        while j < n, isSpace(b[j]) { j += 1 }
        guard j < n else { return nil }
        if b[j] == doubleQuote || b[j] == singleQuote {
            let quote = b[j]
            j += 1
            while j < n, b[j] != quote, b[j] != 0 { j += 1 }
            guard j < n, b[j] == quote else { return nil }
            return j + 1
        }
        if b[j] == greaterThan { return j }
        while j < n, !isSpace(b[j]), b[j] != greaterThan, b[j] != lessThan {
            if b[j] == 0 { return nil }
            j += 1
        }
        return j
    }
}
