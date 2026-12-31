import Foundation

/// Checks whether a rendered block's HTML fragment is self-contained: nothing it opens stays
/// open past the end, and nothing closes an element it did not open.
///
/// The preview's block-level patch inserts each block through its own `<template>`, which
/// closes any open element at the block's boundary. A document with raw HTML split across
/// blocks (say `<div>` in one HTML block and `</div>` in a later one) would therefore parse
/// differently from the whole-document fragment. When any block fails this check, `BlockModel`
/// marks the document for a whole-document update instead of patching individual blocks.
///
/// It also rejects anything that would swallow a later line placeholder (U+0000) into text, a
/// comment or a quoted value, and elements the parser treats by context (table parts outside a
/// table, `template`, HTML tags inside `svg`/`math`).
///
/// Iterative, one forward pass over UTF-8 bytes, linear time (in the style of `DetailsScanner`).
/// Conservative: returns `false` on any ambiguity or unterminated construct.
enum RawHTMLBalance {
    /// Returns `true` only if `html`, parsed as an HTML fragment, opens no element that stays
    /// open and closes no element it did not open.
    static func isSelfContained(_ html: String) -> Bool {
        var copy = html
        return copy.withUTF8 { scan($0) }
    }

    private static let voidElements: Set<[UInt8]> = Set([
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
        "source", "track", "wbr", "keygen", "param",
    ].map { Array($0.utf8) })

    private static let rawTextElements: Set<[UInt8]> = Set([
        "script", "style", "textarea", "title", "xmp", "noembed", "noframes", "noscript", "iframe",
    ].map { Array($0.utf8) })

    /// Elements whose meaning depends on an enclosing `table`.
    private static let tableParts: Set<[UInt8]> = Set([
        "caption", "col", "colgroup", "tbody", "td", "tfoot", "th", "thead", "tr",
    ].map { Array($0.utf8) })

    /// Start tags that end foreign content in the HTML parser.
    private static let foreignBreakouts: Set<[UInt8]> = Set([
        "b", "big", "blockquote", "body", "br", "center", "code", "dd", "div", "dl", "dt", "em", "embed", "h1", "h2", "h3",
        "h4", "h5", "h6", "head", "hr", "i", "img", "li", "listing", "menu", "meta", "nobr", "ol", "p", "pre", "ruby", "s",
        "small", "span", "strong", "strike", "sub", "sup", "table", "tt", "u", "ul", "var",
    ].map { Array($0.utf8) })

    /// Foreign elements whose content is parsed as HTML again, where `<x/>` doesn't close `x`.
    private static let integrationPoints: Set<[UInt8]> = Set([
        "foreignobject", "desc", "title", "mi", "mo", "mn", "ms", "mtext", "annotation-xml",
    ].map { Array($0.utf8) })

    private static let plaintext = Array("plaintext".utf8)
    private static let template = Array("template".utf8)
    private static let table = Array("table".utf8)
    private static let script = Array("script".utf8)
    private static let svg = Array("svg".utf8)
    private static let math = Array("math".utf8)
    private static let cdataPrefix = Array("[cdata[".utf8)

    private static let lessThan = UInt8(ascii: "<")
    private static let greaterThan = UInt8(ascii: ">")
    private static let slash = UInt8(ascii: "/")
    private static let bang = UInt8(ascii: "!")
    private static let question = UInt8(ascii: "?")
    private static let dash = UInt8(ascii: "-")
    private static let equals = UInt8(ascii: "=")
    private static let singleQuote = UInt8(ascii: "'")
    private static let doubleQuote = UInt8(ascii: "\"")

    private static func isLetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x09 || byte == 0x0A || byte == 0x0C || byte == 0x0D || byte == 0x20
    }

    /// The open elements, with counts of the kinds asked about at every tag, so that deep nesting
    /// stays linear.
    private struct OpenElements {
        private var names: [[UInt8]] = []
        private(set) var foreignDepth = 0
        private(set) var tableDepth = 0
        private(set) var integrationDepth = 0

        var isEmpty: Bool { names.isEmpty }

        mutating func push(_ name: [UInt8]) {
            names.append(name)
            count(name, 1)
        }

        /// Closes the innermost element, or returns false if it is not `name`.
        mutating func pop(_ name: [UInt8]) -> Bool {
            guard names.popLast() == name else { return false }
            count(name, -1)
            return true
        }

        private mutating func count(_ name: [UInt8], _ step: Int) {
            if name == RawHTMLBalance.svg || name == RawHTMLBalance.math { foreignDepth += step }
            if name == RawHTMLBalance.table { tableDepth += step }
            if RawHTMLBalance.integrationPoints.contains(name) { integrationDepth += step }
        }
    }

    private static func scan(_ b: UnsafeBufferPointer<UInt8>) -> Bool {
        var open = OpenElements()
        let n = b.count
        var i = 0
        while i < n {
            guard b[i] == lessThan else {
                i += 1
                continue
            }
            let next = i + 1
            guard next < n else { break }
            let c = b[next]
            if c == bang {
                guard let after = scanMarkupDeclaration(b, from: next + 1) else { return false }
                i = after
            } else if c == question {
                guard let after = afterGreaterThan(b, from: next + 1) else { return false }
                i = after
            } else if c == slash {
                guard let after = scanEndTag(b, from: next + 1, open: &open) else {
                    return false
                }
                i = after
            } else if isLetter(c) {
                guard let after = scanStartTag(b, from: next, open: &open) else {
                    return false
                }
                i = after
            } else {
                i = next
            }
        }
        return open.isEmpty
    }

    /// Scans after `<!`: comments, CDATA (rejected), or declarations/bogus comments ending at `>`.
    private static func scanMarkupDeclaration(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let n = b.count
        if start + 1 < n, b[start] == dash, b[start + 1] == dash {
            return endOfComment(b, from: start + 2)
        }
        if matchesPrefix(b, at: start, cdataPrefix) {
            return nil
        }
        return afterGreaterThan(b, from: start)
    }

    /// Scans a start tag whose name starts at `nameStart`.
    private static func scanStartTag(_ b: UnsafeBufferPointer<UInt8>, from nameStart: Int, open: inout OpenElements) -> Int? {
        let nameEnd = endOfName(b, from: nameStart)
        guard let tag = parseTagEnd(b, from: nameEnd) else { return nil }
        let name = lowercasedName(b, nameStart, nameEnd)
        if name == plaintext || name == template { return nil }
        let foreign = open.foreignDepth > 0
        if !foreign, open.tableDepth == 0, tableParts.contains(name) { return nil }
        if foreign, foreignBreakouts.contains(name) { return nil }
        if !foreign, rawTextElements.contains(name) {
            return endOfRawText(b, from: tag.end, name: name, rejectCommentOpen: name == script)
        }
        if voidElements.contains(name) { return tag.end }
        if foreign, tag.selfClosing { return open.integrationDepth > 0 ? nil : tag.end }
        open.push(name)
        return tag.end
    }

    /// Scans an end tag starting right after `</`, verifying it closes the innermost element.
    private static func scanEndTag(_ b: UnsafeBufferPointer<UInt8>, from nameStart: Int, open: inout OpenElements) -> Int? {
        guard nameStart < b.count, isLetter(b[nameStart]) else { return nil }
        let nameEnd = endOfName(b, from: nameStart)
        guard let tag = parseTagEnd(b, from: nameEnd) else { return nil }
        let name = lowercasedName(b, nameStart, nameEnd)
        return open.pop(name) ? tag.end : nil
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

    private static func matchesPrefix(_ b: UnsafeBufferPointer<UInt8>, at start: Int, _ prefix: [UInt8]) -> Bool {
        guard start + prefix.count <= b.count else { return false }
        for offset in 0..<prefix.count where asciiLowercased(b[start + offset]) != prefix[offset] {
            return false
        }
        return true
    }

    private static func nameEquals(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ name: [UInt8]) -> Bool {
        guard end - start == name.count else { return false }
        for offset in 0..<name.count where asciiLowercased(b[start + offset]) != name[offset] {
            return false
        }
        return true
    }

    /// The index after the next `>` at or after `start`, or `nil` if unterminated.
    private static func afterGreaterThan(_ b: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var j = start
        while j < b.count {
            if b[j] == 0 { return nil }
            if b[j] == greaterThan { return j + 1 }
            j += 1
        }
        return nil
    }

    /// The index after a comment whose `<!--` ends just before `start`, or `nil` if unterminated.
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
    /// Returns `nil` if the tag or any quoted attribute value is unterminated.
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
            // Attribute name; its first byte may be `=` or a quote, matching the HTML tokenizer.
            j += 1
            while j < n, !isSpace(b[j]), b[j] != slash, b[j] != greaterThan, b[j] != equals { j += 1 }
            var k = j
            while k < n, isSpace(b[k]) { k += 1 }
            guard k < n, b[k] == equals else {
                j = k
                continue
            }
            k += 1
            while k < n, isSpace(b[k]) { k += 1 }
            guard k < n else { return nil }
            if b[k] == doubleQuote || b[k] == singleQuote {
                let quote = b[k]
                k += 1
                while k < n, b[k] != quote, b[k] != 0 { k += 1 }
                guard k < n, b[k] == quote else { return nil }
                j = k + 1
            } else if b[k] == greaterThan {
                return (k + 1, false)
            } else {
                while k < n, !isSpace(b[k]), b[k] != greaterThan, b[k] != lessThan { k += 1 }
                j = k
            }
        }
        return nil
    }

    /// Advances past the matching `</name...>` of a raw-text element, or returns `nil` if none is
    /// found, if the closing tag is unterminated, or if `rejectCommentOpen` sees `<!--` first.
    private static func endOfRawText(
        _ b: UnsafeBufferPointer<UInt8>,
        from start: Int,
        name: [UInt8],
        rejectCommentOpen: Bool
    ) -> Int? {
        let n = b.count
        var j = start
        while j < n {
            if b[j] == 0 { return nil }
            if rejectCommentOpen, j + 3 < n,
               b[j] == lessThan, b[j + 1] == bang, b[j + 2] == dash, b[j + 3] == dash {
                return nil
            }
            if b[j] == lessThan, j + 1 < n, b[j + 1] == slash {
                let nameStart = j + 2
                let nameEnd = nameStart + name.count
                if nameEnd < n, nameEquals(b, nameStart, nameEnd, name),
                   isSpace(b[nameEnd]) || b[nameEnd] == slash || b[nameEnd] == greaterThan {
                    return parseTagEnd(b, from: nameEnd)?.end
                }
            }
            j += 1
        }
        return nil
    }
}
