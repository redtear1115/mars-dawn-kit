/// Strict reject-only gate for cached Mermaid SVG markup before it is inserted via `innerHTML`.
///
/// This strict reject-only gate, not a second DOMPurify pass, is the sanitization for cached SVG
/// (mars-dawn#808 step 1): cached markup is already the output of Mermaid's own DOMPurify
/// (`securityLevel: "strict"`), that copy is private to `mermaid.min.js` and unreachable from
/// Swift, and DOMPurify does not check URLs inside `<style>`. A false reject only costs a redraw.
///
/// The cache directory is untrusted input, so this gate accepts only the narrow subset of
/// DOMPurify-serialized SVG/HTML that Mermaid emits and rejects everything looser (`use` is left
/// out because nested `use` references multiply without bound). It never rewrites markup, and
/// scans UTF-8 bytes in a single linear pass rather than using `XMLParser` (whose rules disagree
/// with the HTML parser that handles `innerHTML`).
public enum MermaidSVGGate {
    public static func accepts(_ svg: String) -> Bool {
        var parser = Parser(svg)
        return parser.parse()
    }
}

private extension MermaidSVGGate {
    /// Allowed elements, case-sensitive as serialized by Mermaid's DOMPurify pass.
    static let allowedElements: Set<String> = [
        "svg", "g", "defs", "style", "path", "rect", "circle", "ellipse",
        "line", "polyline", "polygon", "text", "tspan", "textPath", "marker",
        "title", "desc", "symbol", "clipPath", "mask", "pattern",
        "linearGradient", "radialGradient", "stop", "filter", "feDropShadow",
        "feGaussianBlur", "feOffset", "feMerge", "feMergeNode", "feFlood",
        "feComposite", "feBlend", "feColorMatrix", "foreignObject", "switch",
        "div", "span", "p", "br", "i", "b", "em", "strong", "u", "s", "code",
        "sub", "sup", "table", "tbody", "tr", "td", "ul", "ol", "li",
    ]

    /// Allowed fixed attribute names (matched ASCII-lowercased; `data-*`, `aria-*`, `xmlns*`
    /// and `href`/`xlink:href` are validated with dedicated rules).
    static let allowedAttributes: Set<String> = [
        // Core & accessibility
        "id", "class", "style", "role", "title", "lang", "dir", "name",
        "xml:space", "xml:id", "version",
        // Geometry & layout
        "x", "y", "x1", "y1", "x2", "y2", "cx", "cy", "r", "rx", "ry",
        "dx", "dy", "width", "height", "d", "points", "viewbox",
        "preserveaspectratio", "transform", "transform-origin", "pathlength",
        "rotate", "textlength", "lengthadjust", "startoffset", "method",
        "spacing", "side",
        // Markers, clips, masks, patterns, gradients, filters
        "refx", "refy", "markerwidth", "markerheight", "markerunits", "orient",
        "marker-start", "marker-mid", "marker-end",
        "clip-path", "clip-rule", "clippathunits",
        "mask", "maskunits", "maskcontentunits", "mask-type",
        "patternunits", "patterncontentunits", "patterntransform",
        "gradientunits", "gradienttransform", "spreadmethod", "fx", "fy", "fr",
        "offset", "stop-color", "stop-opacity",
        "filter", "filterunits", "primitiveunits", "stddeviation",
        "flood-color", "flood-opacity", "in", "in2", "result", "mode",
        "operator", "k1", "k2", "k3", "k4", "type", "values", "edgemode",
        "color-interpolation-filters",
        // Paint, stroke, typography & rendering
        "fill", "fill-opacity", "fill-rule",
        "stroke", "stroke-width", "stroke-opacity", "stroke-dasharray",
        "stroke-dashoffset", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
        "opacity", "color", "visibility", "display", "overflow", "cursor",
        "pointer-events", "paint-order", "vector-effect", "shape-rendering",
        "text-rendering", "color-interpolation",
        "font-family", "font-size", "font-style", "font-weight",
        "font-variant", "font-stretch", "text-anchor", "dominant-baseline",
        "alignment-baseline", "baseline-shift", "text-decoration",
        "letter-spacing", "word-spacing", "direction", "unicode-bidi",
        "writing-mode", "white-space",
        // HTML table cells inside foreignObject
        "colspan", "rowspan", "align", "valign",
    ]

    /// Free-text attributes that may legitimately carry a backslash in diagram labels/ids.
    static let freeTextAttributes: Set<String> = [
        "id", "class", "title", "role", "name", "lang", "dir",
    ]

    static let forbiddenCSSTokens: [[UInt8]] = [
        "@import", "@font-face", "image-set(", "image(", "src(",
        "expression(", "-moz-binding",
    ].map { Array($0.utf8) }

    static let forbiddenSchemes: [[UInt8]] = [
        "javascript:", "data:", "vbscript:",
    ].map { Array($0.utf8) }

    static let urlOpenLiteral = Array("url(".utf8)
    static let svgNamespace = Array("http://www.w3.org/2000/svg".utf8)
    static let xhtmlNamespace = Array("http://www.w3.org/1999/xhtml".utf8)
    static let xlinkNamespace = Array("http://www.w3.org/1999/xlink".utf8)
    static let xmlNamespace = Array("http://www.w3.org/XML/1998/namespace".utf8)

    struct Parser {
        let bytes: [UInt8]
        var index: Int
        var end: Int
        var stack: [String] = []

        init(_ svg: String) {
            let utf8 = Array(svg.utf8)
            var start = 0
            var stop = utf8.count
            while start < stop, isWhitespace(utf8[start]) { start += 1 }
            while stop > start, isWhitespace(utf8[stop - 1]) { stop -= 1 }
            self.bytes = utf8
            self.index = start
            self.end = stop
        }

        mutating func parse() -> Bool {
            guard !hasForbiddenControlBytes(bytes), index < end else { return false }
            guard startsWithRootSVG(), endsWithClosingSVG() else { return false }
            guard parseStartTag(isRoot: true) else { return false }

            while index < end {
                // Content after the root </svg> closes (e.g. a second root) is rejected.
                guard !stack.isEmpty else { return false }
                if bytes[index] == UInt8(ascii: "<") {
                    if index + 1 < end, bytes[index + 1] == UInt8(ascii: "/") {
                        guard parseEndTag() else { return false }
                    } else {
                        guard stack.last != "title" else { return false }
                        guard parseStartTag(isRoot: false) else { return false }
                        if stack.last == "style" {
                            guard parseStyleBodyAndClose() else { return false }
                        }
                    }
                } else {
                    guard parseText() else { return false }
                }
            }
            return stack.isEmpty
        }

        private func startsWithRootSVG() -> Bool {
            guard index + 4 < end,
                  bytes[index] == UInt8(ascii: "<"),
                  bytes[index + 1] == UInt8(ascii: "s"),
                  bytes[index + 2] == UInt8(ascii: "v"),
                  bytes[index + 3] == UInt8(ascii: "g")
            else { return false }
            let next = bytes[index + 4]
            return isWhitespace(next) || next == UInt8(ascii: ">")
        }

        private func endsWithClosingSVG() -> Bool {
            let closing = Array("</svg>".utf8)
            guard end - index >= closing.count else { return false }
            for offset in 0..<closing.count where bytes[end - closing.count + offset] != closing[offset] {
                return false
            }
            return true
        }

        private mutating func parseStartTag(isRoot: Bool) -> Bool {
            guard index < end, bytes[index] == UInt8(ascii: "<") else { return false }
            index += 1
            guard let name = readElementName(), allowedElements.contains(name) else { return false }

            var seenAttributes: Set<String> = []
            var selfClosing = false
            guard parseAttributes(seen: &seenAttributes, selfClosing: &selfClosing) else { return false }

            if selfClosing && (isRoot || name == "style" || name == "title") { return false }
            if !selfClosing && name != "br" {
                stack.append(name)
            }
            return true
        }

        private mutating func parseAttributes(seen: inout Set<String>, selfClosing: inout Bool) -> Bool {
            while index < end {
                let hadSpace = skipWhitespace()
                guard index < end else { return false }
                let byte = bytes[index]
                if byte == UInt8(ascii: ">") {
                    index += 1
                    return true
                }
                if byte == UInt8(ascii: "/") {
                    guard index + 1 < end, bytes[index + 1] == UInt8(ascii: ">") else { return false }
                    index += 2
                    selfClosing = true
                    return true
                }
                // Whitespace is required between the tag name and first attribute, and between attributes.
                guard hadSpace else { return false }
                guard parseAttribute(seen: &seen) else { return false }
            }
            return false
        }

        private mutating func parseAttribute(seen: inout Set<String>) -> Bool {
            guard let rawName = readAttributeName() else { return false }
            let lowerName = asciiLowercasedString(rawName)
            guard seen.insert(lowerName).inserted else { return false }

            let beforeEquals = index
            _ = skipWhitespace()
            var rawValue: ArraySlice<UInt8> = bytes[index..<index]
            if index < end, bytes[index] == UInt8(ascii: "=") {
                index += 1
                _ = skipWhitespace()
                guard index < end else { return false }
                let quote = bytes[index]
                guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { return false }
                index += 1
                let valueStart = index
                while index < end, bytes[index] != quote {
                    if bytes[index] == UInt8(ascii: "<") { return false }
                    index += 1
                }
                guard index < end else { return false }
                rawValue = bytes[valueStart..<index]
                index += 1
            } else {
                index = beforeEquals
            }

            guard let decoded = decodeEntities(rawValue) else { return false }
            return validateAttribute(lowerName: lowerName, raw: rawValue, decoded: decoded[...])
        }

        private mutating func parseEndTag() -> Bool {
            guard index + 2 < end,
                  bytes[index] == UInt8(ascii: "<"),
                  bytes[index + 1] == UInt8(ascii: "/")
            else { return false }
            index += 2
            guard let name = readElementName(), stack.last == name else { return false }
            _ = skipWhitespace()
            guard index < end, bytes[index] == UInt8(ascii: ">") else { return false }
            index += 1
            stack.removeLast()
            return true
        }

        private mutating func parseStyleBodyAndClose() -> Bool {
            let bodyStart = index
            while index < end, bytes[index] != UInt8(ascii: "<") { index += 1 }
            let rawBody = bytes[bodyStart..<index]
            guard let decoded = decodeEntities(rawBody) else { return false }
            guard isSafeCSS(rawBody), isSafeCSS(decoded[...]) else { return false }
            return parseEndTag()
        }

        private mutating func parseText() -> Bool {
            let start = index
            while index < end, bytes[index] != UInt8(ascii: "<") { index += 1 }
            return decodeEntities(bytes[start..<index]) != nil
        }

        private mutating func readElementName() -> String? {
            guard index < end, isASCIILetter(bytes[index]) else { return nil }
            let start = index
            index += 1
            while index < end, isASCIILetter(bytes[index]) || isASCIIDigit(bytes[index]) {
                index += 1
            }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }

        private mutating func readAttributeName() -> ArraySlice<UInt8>? {
            guard index < end, isASCIILetter(bytes[index]) else { return nil }
            let start = index
            index += 1
            while index < end, isAttributeNameByte(bytes[index]) { index += 1 }
            return bytes[start..<index]
        }

        @discardableResult
        private mutating func skipWhitespace() -> Bool {
            let start = index
            while index < end, isWhitespace(bytes[index]) { index += 1 }
            return index > start
        }
    }

    // MARK: Attribute & CSS validation

    static func validateAttribute(lowerName: String, raw: ArraySlice<UInt8>, decoded: ArraySlice<UInt8>) -> Bool {
        if lowerName.hasPrefix("on") { return false }

        if lowerName == "style" {
            return isSafeCSS(raw) && isSafeCSS(decoded)
        }
        if lowerName == "href" || lowerName == "xlink:href" {
            guard decoded.first == UInt8(ascii: "#") else { return false }
            return isSafeAttributeValue(decoded, rejectBackslash: true)
        }
        if lowerName.hasPrefix("xmlns") {
            return isAllowedNamespace(name: lowerName, value: decoded)
        }

        let isData = lowerName.hasPrefix("data-") && lowerName.count > 5
        let isAria = lowerName.hasPrefix("aria-") && lowerName.count > 5
        guard isData || isAria || allowedAttributes.contains(lowerName) else { return false }

        let rejectBackslash = !isData && !isAria && !freeTextAttributes.contains(lowerName)
        return isSafeAttributeValue(decoded, rejectBackslash: rejectBackslash)
    }

    static func isAllowedNamespace(name: String, value: ArraySlice<UInt8>) -> Bool {
        switch name {
        case "xmlns":
            return value.elementsEqual(svgNamespace) || value.elementsEqual(xhtmlNamespace)
        case "xmlns:xlink":
            return value.elementsEqual(xlinkNamespace)
        case "xmlns:xml":
            return value.elementsEqual(xmlNamespace)
        default:
            return false
        }
    }

    static func isSafeAttributeValue(_ value: ArraySlice<UInt8>, rejectBackslash: Bool) -> Bool {
        if rejectBackslash {
            return isSafeCSS(value)
        }
        if containsForbiddenScheme(value) { return false }
        return allURLsAreFragments(value)
    }

    static func isSafeCSS(_ css: ArraySlice<UInt8>) -> Bool {
        if hasForbiddenCSSSyntax(css) || containsForbiddenScheme(css) { return false }
        var i = css.startIndex
        while i < css.endIndex {
            for token in forbiddenCSSTokens where matchesASCIICaseInsensitive(css, at: i, token) {
                return false
            }
            if matchesASCIICaseInsensitive(css, at: i, urlOpenLiteral) {
                guard let after = endOfFragmentURL(css, afterOpenParen: i + urlOpenLiteral.count) else {
                    return false
                }
                i = after
                continue
            }
            i += 1
        }
        return true
    }

    /// Rejects `<`, backslashes and `/*` comments (Mermaid's serialized CSS has no comments).
    static func hasForbiddenCSSSyntax(_ css: ArraySlice<UInt8>) -> Bool {
        var i = css.startIndex
        while i < css.endIndex {
            let byte = css[i]
            if byte == UInt8(ascii: "<") || byte == UInt8(ascii: "\\") { return true }
            if byte == UInt8(ascii: "/"), i + 1 < css.endIndex, css[i + 1] == UInt8(ascii: "*") {
                return true
            }
            i += 1
        }
        return false
    }

    static func allURLsAreFragments(_ value: ArraySlice<UInt8>) -> Bool {
        var i = value.startIndex
        while i < value.endIndex {
            if matchesASCIICaseInsensitive(value, at: i, urlOpenLiteral) {
                guard let after = endOfFragmentURL(value, afterOpenParen: i + urlOpenLiteral.count) else {
                    return false
                }
                i = after
                continue
            }
            i += 1
        }
        return true
    }

    /// Validates `url(#...)` (optionally quoted) starting right after `url(`.
    ///
    /// Whatever this skips is never inspected again by the caller, so the fragment must not be
    /// able to contain a quote, whitespace, newline, bracket or comment.
    static func endOfFragmentURL(_ bytes: ArraySlice<UInt8>, afterOpenParen start: Int) -> Int? {
        var i = start
        while i < bytes.endIndex, isWhitespace(bytes[i]) { i += 1 }
        guard i < bytes.endIndex else { return nil }

        var quote: UInt8?
        if bytes[i] == UInt8(ascii: "\"") || bytes[i] == UInt8(ascii: "'") {
            quote = bytes[i]
            i += 1
        }
        guard i < bytes.endIndex, bytes[i] == UInt8(ascii: "#") else { return nil }
        i += 1

        let idStart = i
        while i < bytes.endIndex, isFragmentIDByte(bytes[i]) { i += 1 }
        guard i > idStart else { return nil }

        if let quote {
            guard i < bytes.endIndex, bytes[i] == quote else { return nil }
            i += 1
        }
        while i < bytes.endIndex, isWhitespace(bytes[i]) { i += 1 }
        guard i < bytes.endIndex, bytes[i] == UInt8(ascii: ")") else { return nil }
        return i + 1
    }

    /// Checks for `javascript:`, `data:`, `vbscript:` ignoring ASCII case and embedded tab/LF/CR
    /// (which browsers strip from URLs).
    static func containsForbiddenScheme(_ bytes: ArraySlice<UInt8>) -> Bool {
        var i = bytes.startIndex
        while i < bytes.endIndex {
            let lower = asciiLowercased(bytes[i])
            if lower == UInt8(ascii: "j") || lower == UInt8(ascii: "d") || lower == UInt8(ascii: "v") {
                for scheme in forbiddenSchemes where matchesIgnoringControlWhitespace(bytes, at: i, scheme) {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    static func matchesIgnoringControlWhitespace(_ bytes: ArraySlice<UInt8>, at start: Int, _ target: [UInt8]) -> Bool {
        var bi = start
        var ti = 0
        while ti < target.count {
            while bi < bytes.endIndex, bytes[bi] == 0x09 || bytes[bi] == 0x0A || bytes[bi] == 0x0D {
                bi += 1
            }
            guard bi < bytes.endIndex, asciiLowercased(bytes[bi]) == target[ti] else { return false }
            bi += 1
            ti += 1
        }
        return true
    }

    // MARK: Entity decoding & byte helpers

    /// Decodes only `&amp; &lt; &gt; &quot; &apos; &nbsp; &#N; &#xH;`; rejects bare `&`, unknown
    /// entities, invalid code points and decoded control characters.
    static func decodeEntities(_ slice: ArraySlice<UInt8>) -> [UInt8]? {
        var output: [UInt8] = []
        output.reserveCapacity(slice.count)
        var i = slice.startIndex
        while i < slice.endIndex {
            let byte = slice[i]
            if byte != UInt8(ascii: "&") {
                output.append(byte)
                i += 1
                continue
            }
            guard let (decoded, next) = parseEntity(slice, at: i) else { return nil }
            output.append(contentsOf: decoded)
            i = next
        }
        return output
    }

    static func parseEntity(_ slice: ArraySlice<UInt8>, at start: Int) -> ([UInt8], Int)? {
        let contentStart = start + 1
        var semi = contentStart
        let limit = min(slice.endIndex, contentStart + 10)
        while semi < limit, slice[semi] != UInt8(ascii: ";") { semi += 1 }
        guard semi < limit, semi > contentStart else { return nil }
        let body = slice[contentStart..<semi]
        let next = semi + 1

        if body.first == UInt8(ascii: "#") {
            return parseNumericEntity(body.dropFirst(), next: next)
        }
        switch String(decoding: body, as: UTF8.self) {
        case "amp": return ([UInt8(ascii: "&")], next)
        case "lt": return ([UInt8(ascii: "<")], next)
        case "gt": return ([UInt8(ascii: ">")], next)
        case "quot": return ([UInt8(ascii: "\"")], next)
        case "apos": return ([UInt8(ascii: "'")], next)
        case "nbsp": return ([0xC2, 0xA0], next)
        default: return nil
        }
    }

    static func parseNumericEntity(_ digits: ArraySlice<UInt8>, next: Int) -> ([UInt8], Int)? {
        guard !digits.isEmpty else { return nil }
        var value: UInt32 = 0
        if digits.first == UInt8(ascii: "x") || digits.first == UInt8(ascii: "X") {
            let hex = digits.dropFirst()
            guard !hex.isEmpty else { return nil }
            for byte in hex {
                guard let d = hexDigitValue(byte) else { return nil }
                value = value &* 16 &+ d
                if value > 0x10FFFF { return nil }
            }
        } else {
            for byte in digits {
                guard isASCIIDigit(byte) else { return nil }
                value = value &* 10 &+ UInt32(byte - UInt8(ascii: "0"))
                if value > 0x10FFFF { return nil }
            }
        }
        guard !isForbiddenControlScalar(value), let scalar = Unicode.Scalar(value) else { return nil }
        return (Array(String(scalar).utf8), next)
    }

    static func hasForbiddenControlBytes(_ bytes: [UInt8]) -> Bool {
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte < 0x20, byte != 0x09 && byte != 0x0A && byte != 0x0D { return true }
            if byte == 0x7F { return true }
            if byte == 0xC2, i + 1 < bytes.count, (0x80...0x9F).contains(bytes[i + 1]) { return true }
            i += 1
        }
        return false
    }

    static func isForbiddenControlScalar(_ value: UInt32) -> Bool {
        if value < 0x20 { return value != 0x09 && value != 0x0A && value != 0x0D }
        return value == 0x7F || (0x80...0x9F).contains(value)
    }

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    static func isASCIILetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    static func isASCIIDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte)
    }

    static func isAttributeNameByte(_ byte: UInt8) -> Bool {
        isASCIILetter(byte) || isASCIIDigit(byte)
            || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ":")
    }

    static func isFragmentIDByte(_ byte: UInt8) -> Bool {
        isASCIILetter(byte) || isASCIIDigit(byte)
            || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
            || byte == UInt8(ascii: ".") || byte == UInt8(ascii: ":")
    }

    static func hexDigitValue(_ byte: UInt8) -> UInt32? {
        if (0x30...0x39).contains(byte) { return UInt32(byte - 0x30) }
        if (0x41...0x46).contains(byte) { return UInt32(byte - 0x41 + 10) }
        if (0x61...0x66).contains(byte) { return UInt32(byte - 0x61 + 10) }
        return nil
    }

    static func asciiLowercasedString(_ slice: ArraySlice<UInt8>) -> String {
        String(decoding: slice.map(asciiLowercased), as: UTF8.self)
    }

    static func matchesASCIICaseInsensitive(_ bytes: ArraySlice<UInt8>, at start: Int, _ target: [UInt8]) -> Bool {
        guard start + target.count <= bytes.endIndex else { return false }
        for offset in 0..<target.count where asciiLowercased(bytes[start + offset]) != target[offset] {
            return false
        }
        return true
    }
}
