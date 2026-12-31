import Foundation
import Markdown

struct HTMLVisitor: MarkupVisitor {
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
    private(set) var escapingInlineHTML = false
    /// When true, records each top-level document unit and writes its lines as `LinePlaceholder`s.
    let blockMode: Bool
    /// Start line of the top-level document unit currently being rendered (in block mode).
    private var currentUnitStartLine: Int?
    /// Top-level body units collected while visiting a `Document` in block mode.
    private(set) var units: [MarkdownRenderer.RenderedUnit] = []

    init(options: MarkdownRenderer.Options, lineOffset: Int, math: MathExtractor.Extraction,
         footnotes: FootnoteExtraction, source: String, escapes: EscapeMap = .none, inNote: Bool = false,
         blockMode: Bool = false) {
        self.options = options
        self.source = SourceBytes(source)
        containers = Callouts.mayContainContainers(source)
        calloutSource = containers ? Callouts.Source(source) : nil
        self.escapes = escapes
        self.lineOffset = lineOffset
        self.math = math
        self.footnotes = footnotes
        self.inNote = inNote
        self.blockMode = blockMode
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
        let collectUnits = blockMode && markup is Document
        if containers, let events = Callouts.events(for: children.map { Callouts.Block($0) }, source: calloutSource) {
            return renderEvents(events, isDocument: collectUnits)
        }
        guard children.contains(where: { $0 is HTMLBlock }) else {
            var html = ""
            for child in children {
                html += collectUnits ? renderDocumentUnit(child) : visit(child)
            }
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
                html += collectUnits ? renderDocumentUnit(children[index]) : visit(children[index])
                index += 1
                continue
            }
            groups = groups.dropFirst()
            let startLine = sourceStartLine(children[index])
            if collectUnits { currentUnitStartLine = startLine }
            var groupHTML = "<div class=\"html-block\"\(lineAttribute(children[index]))>"
            for child in children[group] {
                if let block = child as? HTMLBlock {
                    groupHTML += neutralizingLinkTags(block.rawHTML)
                } else {
                    groupHTML += visit(child)
                }
            }
            groupHTML += "</div>\n"
            if collectUnits {
                units.append(MarkdownRenderer.RenderedUnit(kind: .html, startLine: startLine, html: groupHTML))
            }
            html += groupHTML
            index = group.upperBound + 1
        }
        return html
    }

    /// Renders one plain top-level child of `Document` as a block-mode unit.
    private mutating func renderDocumentUnit(_ child: any Markup) -> String {
        let startLine = sourceStartLine(child)
        currentUnitStartLine = startLine
        let tocBefore = tocRendered
        let unitHTML = visit(child)
        let kind = unitKind(for: child, becameTOC: !tocBefore && tocRendered)
        units.append(MarkdownRenderer.RenderedUnit(kind: kind, startLine: startLine, html: unitHTML))
        return unitHTML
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
    private mutating func renderEvents(_ events: [Callouts.Event], isDocument: Bool = false) -> String {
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
        var unitHTML = ""
        var unitStartLine: Int?
        var unitKind: BlockModel.Kind = .other
        var unitTOCBefore = false
        var unitBlockNode: (any Markup)?
        var inUnit = false

        for (index, event) in events.enumerated() {
            if isDocument, !inUnit {
                inUnit = true
                unitHTML = ""
                unitTOCBefore = tocRendered
                unitBlockNode = nil
                if groupEnd[index] != nil, case .content(let block, _) = event {
                    unitStartLine = sourceStartLine(block.node)
                    unitKind = .html
                } else {
                    switch event {
                    case .content(let block, _):
                        unitStartLine = firstSourceLine(of: block).map { $0 + lineOffset }
                        unitBlockNode = block.node
                        unitKind = .other
                    case .open(let opening):
                        unitStartLine = openingLine(opening).map { $0 + lineOffset }
                        unitKind = .callout
                    case .close:
                        unitStartLine = nil
                        unitKind = .other
                    }
                }
                currentUnitStartLine = unitStartLine
            }

            var piece = ""
            if let end = groupEnd[index], case .content(let block, _) = event {
                groupEnds.append(end)
                piece += "<div class=\"html-block\"\(lineAttribute(block.node))>"
            }
            switch event {
            case .content(let block, let trim):
                if inGroup.contains(index), let raw = block.node as? HTMLBlock, block.inline == nil {
                    piece += neutralizingLinkTags(raw.rawHTML)
                } else {
                    piece += contentHTML(block, trim: trim, bare: spoilers.isEmpty)
                }
            case .open(let opening):
                piece += calloutOpening(opening)
                if case .spoiler = opening { spoilers.append(true) } else { spoilers.append(false) }
                // Whatever stands in a callout is a block of its own, even in a tight list.
                tightListStack.append(false)
            case .close:
                tightListStack.removeLast()
                piece += spoilers.removeLast() ? "</details>\n" : "</div>\n"
            }
            while groupEnds.last == index {
                groupEnds.removeLast()
                piece += "</div>\n"
            }

            if isDocument {
                unitHTML += piece
                if spoilers.isEmpty, groupEnds.isEmpty {
                    let kind = unitBlockNode.map { self.unitKind(for: $0, becameTOC: !unitTOCBefore && tocRendered) } ?? unitKind
                    units.append(MarkdownRenderer.RenderedUnit(kind: kind, startLine: unitStartLine, html: unitHTML))
                    html += unitHTML
                    inUnit = false
                }
            } else {
                html += piece
            }
        }
        if isDocument, inUnit {
            let kind = unitBlockNode.map { self.unitKind(for: $0, becameTOC: !unitTOCBefore && tocRendered) } ?? unitKind
            units.append(MarkdownRenderer.RenderedUnit(kind: kind, startLine: unitStartLine, html: unitHTML))
            html += unitHTML
        }
        return html
    }

    /// The 1-based file line where `markup` starts.
    private func sourceStartLine(_ markup: any Markup) -> Int? {
        markup.range.map { $0.lowerBound.line + lineOffset }
    }

    private func firstSourceLine(of block: Callouts.Block) -> Int? {
        if let range = block.inline {
            return block.inlines[range].first?.range?.lowerBound.line
        }
        return block.node.range?.lowerBound.line
    }

    private func openingLine(_ opening: Callouts.Opening) -> Int? {
        switch opening {
        case .callout(_, _, let line), .spoiler(_, _, let line):
            return line
        }
    }

    private func unitKind(for node: any Markup, becameTOC: Bool) -> BlockModel.Kind {
        switch node {
        case is Heading: return .heading
        case is Paragraph: return becameTOC ? .tableOfContents : .paragraph
        case let codeBlock as CodeBlock:
            if MathExtractor.isMathFence(language: codeBlock.language) { return .math }
            return codeBlockLanguage(codeBlock).lowercased() == "mermaid" ? .mermaid : .codeBlock
        case is Table: return .table
        case is UnorderedList, is OrderedList: return .list
        case let blockQuote as BlockQuote:
            return Callouts.alert(in: blockQuote) != nil ? .callout : .blockQuote
        case is HTMLBlock: return .html
        case is ThematicBreak: return .thematicBreak
        default: return .other
        }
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
        let absolute = line + lineOffset
        if blockMode {
            return LinePlaceholder.attribute(absolute - (currentUnitStartLine ?? 0))
        }
        return " data-line=\"\(absolute)\""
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

    private func codeBlockLanguage(_ codeBlock: CodeBlock) -> String {
        codeBlock.language?
            .split(whereSeparator: \.isWhitespace).first
            .map(String.init)?
            // HackMD suffixes (`js=`, `js=101`, `js!`, `js=+`) follow the language; none is rendered.
            .prefix { $0 != "=" && $0 != "!" }
            .filter { $0.isLetter || $0.isNumber || "_+#.-".contains($0) } ?? ""
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) -> String {
        // Before the language is cleaned up: a rewritten `$$` block carries its placeholder in
        // the info string, which the clean-up would strip.
        if MathExtractor.isMathFence(language: codeBlock.language) {
            let tex = math.tex(forMathFence: codeBlock.language, code: codeBlock.code)
            return MarkdownRenderer.mathHTML(tex: tex, display: true, lineAttribute: lineAttribute(codeBlock))
        }
        let language = codeBlockLanguage(codeBlock)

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
