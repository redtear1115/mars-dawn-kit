import Markdown

extension HTMLVisitor {
    mutating func defaultVisit(_ markup: any Markup) -> String {
        visitChildren(markup)
    }

    mutating func visitChildren(_ markup: any Markup) -> String {
        visitChildren(markup, children: Array(markup.children))
    }

    /// `children` of `markup`, or some of them (the part of a paragraph between two markers).
    mutating func visitChildren(_ markup: any Markup, children: [any Markup]) -> String {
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
    func textHTML(_ string: String, searchable: Bool) -> String {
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
}
