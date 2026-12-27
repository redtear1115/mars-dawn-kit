import Markdown

extension MathExtractionEngine {
    struct BlockEntry {
        let kind: ObjectIdentifier
        let firstLine: Int
        let lastLine: Int
        /// A paragraph whose parent is the document: the only shape a display math rewrite turns
        /// into a fence. Recorded so the original document's entries can be compared
        /// against any round's display lines without keeping the document itself.
        let isTopLevelParagraph: Bool

        /// The same entry as the rewrite would leave it. A rewritten display math
        /// paragraph reads as a code block.
        func substituting(displayLines: Set<Int>) -> BlockEntry {
            guard isTopLevelParagraph, displayLines.contains(firstLine) else { return self }
            return BlockEntry(kind: ObjectIdentifier(CodeBlock.self), firstLine: firstLine,
                              lastLine: lastLine, isTopLevelParagraph: isTopLevelParagraph)
        }
    }

    static func isInlineContainer(_ node: any Markup) -> Bool {
        node is Paragraph || node is Heading || node is Table.Cell
    }

    /// Visits block-level nodes in document order, calling `visit` with the number of
    /// enclosing block quotes. Returning false skips the node's children.
    static func walkBlocks(_ document: Document, _ steps: inout Int, _ visit: (any Markup, Int) -> Bool) {
        var stack: [(any Markup, Int)] = [(document, 0)]
        while let (node, quoteDepth) = stack.popLast() {
            steps += 1
            guard node is Document || visit(node, quoteDepth) else { continue }
            let childDepth = quoteDepth + (node is BlockQuote ? 1 : 0)
            for child in Array(node.children).reversed() where !(child is InlineMarkup) {
                stack.append((child, childDepth))
            }
        }
    }

    /// Calls `visit` for every descendant of `node` in document order. Returning false skips
    /// that descendant's children.
    static func walkDescendants(_ node: any Markup, _ steps: inout Int, _ visit: (any Markup) -> Bool) {
        var stack: [any Markup] = Array(node.children).reversed()
        while let current = stack.popLast() {
            steps += 1
            guard visit(current), current.childCount > 0 else { continue }
            stack.append(contentsOf: Array(current.children).reversed())
        }
    }

    /// Links, images, code spans, inline HTML, emphasis and strong emphasis under `node`,
    /// keyed by kind and content.
    static func inlineSignature(_ node: any Markup, _ steps: inout Int) -> [String: Int] {
        var signature: [String: Int] = [:]
        Self.walkDescendants(node, &steps) { child in
            let key: String? = switch child {
            case let link as Link: "L" + (link.destination ?? "") + "\u{0}" + (link.title ?? "")
            case let image as Image: "I" + (image.source ?? "") + "\u{0}" + (image.title ?? "")
            case let code as InlineCode: "C" + code.code
            case let html as InlineHTML: "H" + html.rawHTML
            case is Emphasis: "E"
            case is Strong: "S"
            default: nil
            }
            if let key { signature[key, default: 0] += 1 }
            return true
        }
        return signature
    }

    // MARK: Rewriting

    /// Rewrites the active containers. Returns the markdown, the expressions and, for each
    /// expression index, the candidate it came from.
    func build(_ active: Set<Int>) -> (String, [MathExtractor.Expression], [Int], steps: Int) {
        var steps = s.count  // the copy into `out`
        var out: [UInt8] = []
        out.reserveCapacity(s.count)
        var expressions: [MathExtractor.Expression] = []
        var order: [Int] = []
        var position = 0
        func replace(_ range: Range<Int>, with bytes: [UInt8]) {
            out += s[position..<range.lowerBound]
            out += bytes
            position = range.upperBound
        }
        for (index, candidate) in candidates.enumerated() {
            steps += 1
            guard active.contains(candidate.container) else { continue }
            let placeholder = MathExtractor.placeholder(index: expressions.count, nonce: nonceBytes)
            expressions.append(.init(tex: candidate.tex, display: candidate.display, isBlock: candidate.fence != nil))
            order.append(index)
            if let fence = candidate.fence {
                replace(fence.openingLine, with: fence.fence + Array("math ".utf8) + placeholder)
                replace(fence.closingLine, with: fence.fence)
            } else {
                replace(candidate.range, with: placeholder)
            }
        }
        out += s[position...]
        return (String(decoding: out, as: UTF8.self), expressions, order, steps)
    }

    // MARK: Pass 2

    /// The document's block structure as plain values. Which top-level paragraphs a round
    /// turns into fences is recorded per entry rather than applied here, so the original
    /// document's entries are taken once and then compared against any round's display
    /// lines with `BlockEntry.substituting(displayLines:)`, without keeping the document.
    func blockEntries(_ document: Document, _ steps: inout Int) -> [BlockEntry] {
        var entries: [BlockEntry] = []
        Self.walkBlocks(document, &steps) { node, _ in
            let first = node.range?.lowerBound.line ?? 0
            entries.append(BlockEntry(kind: ObjectIdentifier(type(of: node)), firstLine: first,
                                      lastLine: node.range?.upperBound.line ?? first,
                                      isTopLevelParagraph: node is Paragraph && node.parent is Document))
            return true
        }
        return entries
    }

    /// Returns the active containers that failed the structural check, and the steps it took.
    func check(_ document: Document, active: Set<Int>, order: [Int],
               originalBlocks: [BlockEntry]) -> (Set<Int>, Int) {
        // Separate counters, so no closure below touches one another is passing `inout`.
        var walked = 0, walkedInside = 0, signed = 0, scanned = 0
        func placeholders(in string: String) -> [Int] {
            scanned += string.utf8.count
            return MathExtractor.placeholderIndices(in: string, nonce: nonce)
        }
        var failed = Set<Int>()
        var found = [Int](repeating: 0, count: order.count)
        func container(of index: Int) -> Int? {
            index < order.count ? candidates[order[index]].container : nil
        }
        func reject(_ indices: [Int]) {
            for index in indices { if let owner = container(of: index) { failed.insert(owner) } }
        }

        // Where the rewritten containers ended up.
        var keyToContainer: [ContainerKey: Int] = [:]
        for index in active where !containers[index].isDisplay { keyToContainer[containers[index].key] = index }
        scanned += active.count
        var seen = Set<Int>()
        var ordinals: [Int: Int] = [:]
        Self.walkBlocks(document, &walked) { node, _ in
            if let code = node as? CodeBlock {
                reject(placeholders(in: code.code))
                let info = code.language ?? ""
                var infoIndices = placeholders(in: info)
                if let index = MathExtractor.blockPlaceholderIndex(info: info, nonce: nonce),
                   let owner = container(of: index), containers[owner].isDisplay, code.parent is Document,
                   code.range?.lowerBound.line == containers[owner].firstLine {
                    found[index] += 1
                    infoIndices.removeAll { $0 == index }
                }
                reject(infoIndices)
                return false
            }
            if let html = node as? HTMLBlock {
                reject(placeholders(in: html.rawHTML))
                return false
            }
            guard Self.isInlineContainer(node) else { return true }
            // cmark-gfm gives some containers no range (a paragraph split off before a
            // table, for one). They own nothing, so any placeholder in them is rejected.
            var owner: Int?
            if let range = node.range {
                let line = range.lowerBound.line
                let key = ContainerKey(line: line, ordinal: ordinals[line, default: 0])
                ordinals[line] = key.ordinal + 1
                owner = keyToContainer[key]
            }
            if let owner {
                seen.insert(owner)
                if Self.inlineSignature(node, &signed) != containers[owner].expectedSignature { failed.insert(owner) }
            }
            // Placeholders count only in plain text of their own container, outside images.
            Self.walkDescendants(node, &walkedInside) { child in
                switch child {
                case let text as Text:
                    for index in placeholders(in: text.string) {
                        guard let expected = container(of: index) else { continue }
                        // A display placeholder in text is never expanded; its fence is checked above.
                        if containers[expected].isDisplay { continue }
                        if expected == owner { found[index] += 1 } else { reject([index]) }
                    }
                    return false
                case let link as Link:
                    reject(placeholders(in: (link.destination ?? "") + (link.title ?? "")))
                    return true
                case let image as Image:
                    let strings = [image.source ?? "", image.title ?? "", image.plainText]
                    reject(strings.flatMap { placeholders(in: $0) })
                    return false
                case let code as InlineCode:
                    reject(placeholders(in: code.code))
                    return false
                case let html as InlineHTML:
                    reject(placeholders(in: html.rawHTML))
                    return false
                default:
                    return true
                }
            }
            return false
        }
        for index in active where !containers[index].isDisplay && !seen.contains(index) { failed.insert(index) }
        for (index, count) in found.enumerated() where count != 1 { reject([index]) }
        scanned += active.count + found.count

        // Block structure must be unchanged, except rewritten display math paragraphs. A structural
        // change also disturbs the containers after it, so only the blamed containers are
        // reverted this round; the next round checks the rest again.
        let displayLines = Set(active.filter { containers[$0].isDisplay }.map { containers[$0].firstLine })
        let before = displayLines.isEmpty ? originalBlocks : originalBlocks.map { $0.substituting(displayLines: displayLines) }
        var entrySteps = 0
        let after = blockEntries(document, &entrySteps)
        scanned += active.count + before.count
        let differs = before.indices.first { index in
            scanned += 1
            return index >= after.count || before[index].kind != after[index].kind
                || before[index].firstLine != after[index].firstLine
        }
        if let mismatch = differs ?? (before.count < after.count ? before.count : nil) {
            // Blame the containers within the original block first, then the new one, then all.
            func touching(_ entry: BlockEntry?) -> Set<Int> {
                guard let entry else { return [] }
                return active.filter { containers[$0].firstLine <= entry.lastLine && containers[$0].lastLine >= entry.firstLine }
            }
            var touched = touching(mismatch < before.count ? before[mismatch] : nil)
            if touched.isEmpty { touched = touching(mismatch < after.count ? after[mismatch] : nil) }
            scanned += 2 * active.count
            return (touched.isEmpty ? active : touched, walked + walkedInside + signed + scanned + entrySteps)
        }
        return (failed, walked + walkedInside + signed + scanned + entrySteps)
    }
}
