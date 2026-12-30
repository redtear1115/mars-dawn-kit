import Foundation
import Markdown

struct MathExtractionEngine {
    struct Container {
        let key: ContainerKey
        let firstLine: Int
        let lastLine: Int
        let isDisplay: Bool
        /// Signature expected after rewriting; nil when the math enclosed something the
        /// container does not have (the container is never rewritten then).
        let expectedSignature: [String: Int]?
    }

    struct FenceRewrite {
        let openingLine: Range<Int>
        let closingLine: Range<Int>
        let fence: [UInt8]
    }

    struct Candidate {
        let container: Int
        let range: Range<Int>
        let tex: String
        let display: Bool
        let fence: FenceRewrite?
    }

    /// Identifies a paragraph, heading or table cell by its first source line and its
    /// position among containers starting on that line. Stable across the two parses because
    /// rewriting never changes line counts.
    struct ContainerKey: Hashable {
        let line: Int
        let ordinal: Int
    }

    private static let maxRounds = 3

    private let body: String
    let s: [UInt8]
    let nonce: String
    let nonceBytes: [UInt8]
    private var lineStarts: [Int] = []
    private var lineEnds: [Int] = []
    private var mask: [UInt8] = []
    private(set) var containers: [Container] = []
    private(set) var candidates: [Candidate] = []
    private var lengthChecker = MathExpressionLengthChecker()
    var lengthCheckSteps: Int { lengthChecker.steps }
    private var nextLinkZone = 0
    /// The extractor's own work so far: one per node visited, line or byte scanned, or entry
    /// searched (`MathExtractor.extractCountingWork`). Every loop in the engine adds to it.
    private(set) var steps = 0

    init(body: String, nonce: String) {
        self.body = body
        s = Array(body.utf8)
        self.nonce = nonce
        nonceBytes = Array(nonce.utf8)
        // Line endings as CommonMark counts them: LF, CR LF or a lone CR.
        var start = 0
        var position = 0
        while position < s.count {
            steps += 1
            switch s[position] {
            case MathByte.newline:
                lineStarts.append(start)
                lineEnds.append(position)
                position += 1
                start = position
            case MathByte.carriageReturn:
                lineStarts.append(start)
                lineEnds.append(position)
                position += position + 1 < s.count && s[position + 1] == MathByte.newline ? 2 : 1
                start = position
            default:
                position += 1
            }
        }
        lineStarts.append(start)
        lineEnds.append(s.count)
    }

    /// Runs both passes. `original` is the parse of `body`, made by the caller inside a
    /// `MarkdownParsing.withDocument` body; it never leaves that body, and neither does
    /// any parse made here.
    mutating func run(_ original: Document) -> (String, [MathExtractor.Expression]) {
        // Block nodes in document order. cmark-gfm sometimes reports an end past the next
        // block (a setext heading before a lone CR, for one), so each container is also
        // cut off where the next block starts.
        var blocks: [(node: any Markup, start: Int, quoteDepth: Int)] = []
        var visited = 0
        var walked = 0
        Self.walkBlocks(original, &walked) { node, quoteDepth in
            // Past the limit, stop descending; the body is returned unchanged below.
            visited += 1
            guard visited <= MathExtractor.maxBlocks else { return false }
            if let range = node.range { blocks.append((node, offset(range.lowerBound), quoteDepth)) }
            return !Self.isInlineContainer(node)
        }
        steps += walked
        guard visited <= MathExtractor.maxBlocks else { return (body, []) }
        mask = [UInt8](repeating: 0, count: s.count)
        var ordinals: [Int: Int] = [:]
        for (index, block) in blocks.enumerated() {
            steps += 1
            guard Self.isInlineContainer(block.node) else { continue }
            guard let range = block.node.range else { continue }
            let line = range.lowerBound.line
            let ordinal = ordinals[line, default: 0]
            ordinals[line] = ordinal + 1
            guard candidates.count < MathExtractor.maxExpressionCount else { continue }
            var searched = 0
            let limit = blocks[(index + 1)...].first { searched += 1; return $0.start > block.start }?.start ?? s.count
            steps += searched
            collect(block.node, range: range, limit: limit,
                    key: ContainerKey(line: line, ordinal: ordinal), quoteDepth: block.quoteDepth)
        }
        mask = []
        guard !candidates.isEmpty else { return (body, []) }

        var entrySteps = 0
        let originalBlocks = blockEntries(original, &entrySteps)
        steps += entrySteps
        // Pass 1 is done, so the state the check reads never changes again. A copy of it
        // is what the nested worker bodies capture; the document itself is not captured,
        // because it is not `Sendable` and must not escape its own body.
        let checker = self
        var active = Set(containers.indices.filter { containers[$0].expectedSignature != nil })
        for _ in 0..<Self.maxRounds {
            guard !active.isEmpty else { break }
            let (markdown, expressions, order, buildSteps) = build(active)
            steps += buildSteps
            let round = active
            // Nested: already on the worker, so this parse runs inline there.
            let checked = MarkdownParsing.withDocument(markdown, reuseInSession: true) { outcome -> (Set<Int>, Int)? in
                guard case .document(let rewritten) = outcome else { return nil }
                return checker.check(rewritten, active: round, order: order, originalBlocks: originalBlocks)
            }
            // A rewrite the worker refuses can't be checked, so it is never used.
            guard let (failed, checkSteps) = checked else { return (body, []) }
            steps += checkSteps
            if failed.isEmpty { return (markdown, expressions) }
            active.subtract(failed)
        }
        return (body, [])
    }

    // MARK: Pass 1

    private func offset(_ location: SourceLocation) -> Int {
        let line = min(max(location.line, 1), lineStarts.count) - 1
        return min(max(lineStarts[line] + location.column - 1, lineStarts[line]), lineEnds[line])
    }

    /// Where cmark-gfm's column count starts on a continuation line: after the block-quote
    /// markers and all leading whitespace.
    private mutating func contentStart(line: Int, quoteDepth: Int) -> Int {
        var position = lineStarts[line - 1]
        let end = lineEnds[line - 1]
        var remaining = quoteDepth
        while remaining > 0 {
            steps += 1
            while position < end, MathByte.isSpaceOrTab(s[position]) { steps += 1; position += 1 }
            guard position < end, s[position] == MathByte.greater else { break }
            position += 1
            remaining -= 1
        }
        while position < end, MathByte.isSpaceOrTab(s[position]) { steps += 1; position += 1 }
        return position
    }

    /// 1-based line containing a byte offset.
    private mutating func line(containing position: Int) -> Int {
        var low = 0, high = lineStarts.count - 1
        while low < high {
            steps += 1
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= position { low = mid } else { high = mid - 1 }
        }
        return low + 1
    }

    private mutating func collect(_ node: any Markup, range: SourceRange, limit: Int, key: ContainerKey, quoteDepth: Int) {
        let start = offset(range.lowerBound)
        let firstLine = range.lowerBound.line
        guard firstLine <= lineStarts.count, start < limit else { return }
        var end = max(start, offset(range.upperBound))
        var lastLine = max(firstLine, min(range.upperBound.line, lineStarts.count))
        if end > limit {
            end = limit
            lastLine = max(firstLine, line(containing: end - 1))
            end = min(end, lineEnds[lastLine - 1])
        }
        guard containsMathOpener(in: start..<end) else { return }

        if node is Paragraph, node.parent is Document, lastLine > firstLine {
            if let display = displayRewrite(start: start, end: end, firstLine: firstLine, lastLine: lastLine) {
                let previousEnd = candidates.last.map { $0.fence?.closingLine.upperBound ?? $0.range.upperBound } ?? 0
                if let display, display.fence.openingLine.lowerBound >= previousEnd {
                    containers.append(Container(key: key, firstLine: firstLine, lastLine: lastLine,
                                                isDisplay: true, expectedSignature: [:]))
                    candidates.append(Candidate(container: containers.count - 1, range: display.range,
                                                tex: display.tex, display: true, fence: display.fence))
                }
                return
            }
        }

        // Positions of inline nodes. cmark-gfm reports columns on continuation lines as if
        // the line started at the container's first column, so map them back.
        let startColumn = range.lowerBound.column
        func map(_ location: SourceLocation) -> Int? {
            let line = location.line
            guard line >= firstLine, line <= lastLine else { return nil }
            let base = line == firstLine ? lineStarts[line - 1] : contentStart(line: line, quoteDepth: quoteDepth)
            let column = line == firstLine ? location.column - 1 : location.column - startColumn
            guard column >= 0, base + column <= lineEnds[line - 1] else { return nil }
            return base + column
        }
        func mapped(_ markup: any Markup) -> Range<Int>? {
            guard let range = markup.range, let lower = map(range.lowerBound), let upper = map(range.upperBound),
                  lower < upper else { return nil }
            return lower..<upper
        }
        func matches(_ range: Range<Int>, first: Set<UInt8>, last: Set<UInt8>) -> Bool {
            first.contains(s[range.lowerBound]) && last.contains(s[range.upperBound - 1])
        }

        var links: [Range<Int>] = []
        var linkTexts: [Range<Int>] = []
        var opaque: [Range<Int>] = []
        var reliable = true
        var walked = 0
        Self.walkDescendants(node, &walked) { child in
            guard reliable else { return false }
            switch child {
            case let link as Link:
                guard let whole = mapped(link), matches(whole, first: [MathByte.openBracket, MathByte.less],
                                                         last: [MathByte.closeParen, MathByte.closeBracket, MathByte.greater]) else {
                    reliable = false
                    return false
                }
                links.append(whole)
                if s[whole.lowerBound] == MathByte.less { return false }  // autolink: all opaque
                let positioned = link.children.filter { $0.range != nil }
                if let first = positioned.first, let last = positioned.last {
                    guard let textStart = mapped(first)?.lowerBound, let textEnd = mapped(last)?.upperBound,
                          textStart == whole.lowerBound + 1, textEnd < whole.upperBound,
                          s[textEnd] == MathByte.closeBracket else {
                        reliable = false
                        return false
                    }
                    linkTexts.append(textStart..<textEnd)
                }
                return true
            case let image as Image:
                guard let whole = mapped(image),
                      matches(whole, first: [MathByte.bang], last: [MathByte.closeParen, MathByte.closeBracket]) else {
                    reliable = false
                    return false
                }
                opaque.append(whole)
                return false
            case let code as InlineCode:
                guard let whole = mapped(code), matches(whole, first: [MathByte.backtick], last: [MathByte.backtick]) else {
                    reliable = false
                    return false
                }
                opaque.append(whole)
                return false
            case let html as InlineHTML:
                guard let whole = mapped(html), matches(whole, first: [MathByte.less], last: [MathByte.greater]),
                      html.rawHTML.contains(where: \.isNewline)
                        || s[whole].elementsEqual(html.rawHTML.utf8) else {
                    reliable = false
                    return false
                }
                opaque.append(whole)
                return false
            default:
                return true
            }
        }
        steps += walked
        guard reliable else { return }

        // Zones: 1 = scannable, 2 = opaque, 3... = the text of one link.
        fillMask(start..<end, 1)
        for range in links { fillMask(range, 2) }
        for range in linkTexts {
            fillMask(range, UInt8(3 + nextLinkZone % 253))
            nextLinkZone += 1
        }
        for range in opaque { fillMask(range, 2) }

        let firstCandidate = candidates.count
        let containerIndex = containers.count
        for line in firstLine...lastLine {
            steps += 1
            let segmentStart = line == firstLine ? start : lineStarts[line - 1]
            let segmentEnd = line == lastLine ? end : lineEnds[line - 1]
            if segmentStart < segmentEnd {
                scanSegment(segmentStart..<segmentEnd, container: containerIndex)
            }
        }
        fillMask(start..<end, 0)
        guard candidates.count > firstCandidate else { return }

        // What the rewritten container should still contain: everything except what the
        // math enclosed (estimated by parsing each expression on its own). Nested: this
        // runs inline on the worker the body's parse already opened.
        var signatureSteps = 0
        var expected: [String: Int]? = Self.inlineSignature(node, &signatureSteps)
        steps += signatureSteps
        for candidate in candidates[firstCandidate...] {
            steps += 1 + candidate.tex.utf8.count
            guard candidate.tex.utf8.contains(where: { MathByte.structural.contains($0) }) else { continue }
            let tex = candidate.tex
            let counted = MarkdownParsing.withDocument(tex) { outcome -> ([String: Int], Int)? in
                guard case .document(let document) = outcome else { return nil }
                var texSteps = 0
                return (Self.inlineSignature(document, &texSteps), texSteps)
            }
            steps += counted?.1 ?? 0
            let signature = counted?.0
            // TeX the worker refuses leaves no way to tell what the math encloses, so the
            // container is never rewritten and its math stays as source. Defensive: the
            // TeX is a run of bytes from one line of a body the worker already accepted,
            // so its tree is a sub-tree of that body's and can't be over a budget
            // (`texIsNeverDeeperThanTheBodyItCameFrom`).
            guard let signature else { expected = nil; break }
            for (key, count) in signature {
                steps += 1
                let remaining = (expected?[key] ?? 0) - count
                if remaining < 0 { expected = nil; break }
                expected?[key] = remaining == 0 ? nil : remaining
            }
            if expected == nil { break }
        }
        containers.append(Container(key: key, firstLine: firstLine, lastLine: lastLine,
                                    isDisplay: false, expectedSignature: expected))
    }

    /// For a multi-line top-level paragraph: nil if it is not a display math paragraph,
    /// `.some(nil)` if it is too long to extract, otherwise the rewrite.
    private mutating func displayRewrite(start: Int, end: Int, firstLine: Int, lastLine: Int)
        -> (range: Range<Int>, tex: String, fence: FenceRewrite)?? {
        var e = end
        while e > start, MathByte.isWhitespace(s[e - 1]) { steps += 1; e -= 1 }
        guard e - start >= 4 else { return nil }
        let closingStart: UInt8
        let closingEnd: UInt8
        switch (s[start], s[start + 1]) {
        case (MathByte.dollar, MathByte.dollar): (closingStart, closingEnd) = (MathByte.dollar, MathByte.dollar)
        case (MathByte.backslash, MathByte.openBracket): (closingStart, closingEnd) = (MathByte.backslash, MathByte.closeBracket)
        default: return nil
        }
        guard s[e - 2] == closingStart, s[e - 1] == closingEnd else { return nil }
        let texRange = (start + 2)..<(e - 2)
        // The final delimiter must be the first unescaped closer.
        var backslashes = 0
        for position in texRange {
            steps += 1
            let byte = s[position]
            if byte == closingStart, backslashes % 2 == 0, s[position + 1] == closingEnd { return nil }
            backslashes = byte == MathByte.backslash ? backslashes + 1 : 0
        }
        guard backslashes % 2 == 0 else { return nil }
        if lengthChecker.exceedsLimit(s, texRange.lowerBound, texRange.upperBound) { return .some(nil) }

        var longestRun = 0, run = 0
        for position in lineStarts[firstLine - 1]..<lineEnds[lastLine - 1] {
            steps += 1
            run = s[position] == MathByte.backtick ? run + 1 : 0
            longestRun = max(longestRun, run)
        }
        let fence = FenceRewrite(
            openingLine: lineStarts[firstLine - 1]..<lineEnds[firstLine - 1],
            closingLine: lineStarts[lastLine - 1]..<lineEnds[lastLine - 1],
            fence: [UInt8](repeating: MathByte.backtick, count: max(3, longestRun + 1))
        )
        return (texRange, String(decoding: s[texRange], as: UTF8.self), fence)
    }

    private mutating func fillMask(_ range: Range<Int>, _ value: UInt8) {
        guard !range.isEmpty else { return }
        steps += range.count
        mask.withUnsafeMutableBufferPointer { buffer in
            UnsafeMutableBufferPointer(rebasing: buffer[range]).update(repeating: value)
        }
    }

    private mutating func contains(_ byte: UInt8, in range: Range<Int>) -> Bool {
        guard !range.isEmpty else { return false }
        steps += range.count
        return s.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { preconditionFailure("A non-empty range implies a non-empty buffer") }
            return memchr(base + range.lowerBound, Int32(byte), range.count) != nil
        }
    }

    private mutating func containsMathOpener(in range: Range<Int>) -> Bool {
        if contains(MathByte.dollar, in: range) { return true }
        guard contains(MathByte.backslash, in: range) else { return false }
        steps += range.count
        return containsLatexOpener(s[range])
    }

    /// Closer candidates of one kind, per zone, with forward-only cursors.
    private struct Closers {
        private var top: [Int] = []  // zone 1, the common case
        private var topCursor = 0
        private var links: [UInt8: [Int]] = [:]
        private var linkCursors: [UInt8: Int] = [:]
        // Keep length checks local to the delimiter and zone. Rejected openers often
        // share a closer, even when openers of other kinds appear between them.
        private var lengths: [UInt8: MathExpressionLengthChecker] = [:]
        /// Cursor moves and length checks, for the engine's `steps`.
        private(set) var steps = 0

        var isEmpty: Bool { top.isEmpty && links.isEmpty }

        mutating func append(_ position: Int, zone: UInt8) {
            if zone == 1 { top.append(position) } else { links[zone, default: []].append(position) }
        }

        mutating func next(zone: UInt8, from start: Int) -> Int? {
            if zone == 1 {
                while topCursor < top.count, top[topCursor] < start { steps += 1; topCursor += 1 }
                return topCursor < top.count ? top[topCursor] : nil
            }
            guard let list = links[zone] else { return nil }
            var cursor = linkCursors[zone, default: 0]
            while cursor < list.count, list[cursor] < start { steps += 1; cursor += 1 }
            linkCursors[zone] = cursor
            return cursor < list.count ? list[cursor] : nil
        }

        mutating func nextWithinLength(zone: UInt8, from start: Int, in bytes: [UInt8]) -> Int? {
            guard let end = next(zone: zone, from: start) else { return nil }
            guard end - start > MathExtractor.maxExpressionLength else { return end }
            let before = lengths[zone]?.steps ?? 0
            let exceeds = lengths[zone, default: MathExpressionLengthChecker()].exceedsLimit(bytes, start, end)
            steps += (lengths[zone]?.steps ?? 0) - before
            return exceeds ? nil : end
        }
    }

    private struct LineClosers {
        var singles = Closers()
        var doubles = Closers()
        var parens = Closers()
        var brackets = Closers()

        var isEmpty: Bool { singles.isEmpty && doubles.isEmpty && parens.isEmpty && brackets.isEmpty }
        var steps: Int { singles.steps + doubles.steps + parens.steps + brackets.steps }
    }

    private mutating func findClosers(in segment: Range<Int>) -> LineClosers {
        var closers = LineClosers()
        var backslashes = 0
        for position in segment {
            steps += 1
            let byte = s[position]
            let zone = mask[position]
            if backslashes % 2 == 0, zone == 1 || zone >= 3 {
                let next = position + 1
                if byte == MathByte.dollar {
                    if next < segment.upperBound, s[next] == MathByte.dollar, mask[next] == zone {
                        closers.doubles.append(position, zone: zone)
                    }
                    if position > segment.lowerBound, !MathByte.isWhitespace(s[position - 1]),
                       !(next < segment.upperBound && MathByte.isDigit(s[next])) {
                        closers.singles.append(position, zone: zone)
                    }
                } else if byte == MathByte.backslash, next < segment.upperBound, mask[next] == zone {
                    switch s[next] {
                    case MathByte.closeParen: closers.parens.append(position, zone: zone)
                    case MathByte.closeBracket: closers.brackets.append(position, zone: zone)
                    default: break
                    }
                }
            }
            backslashes = byte == MathByte.backslash ? backslashes + 1 : 0
        }
        return closers
    }

    /// Finds math within one source line, left to right.
    private mutating func scanSegment(_ segment: Range<Int>, container: Int) {
        guard containsMathOpener(in: segment) else { return }
        var closers = findClosers(in: segment)
        guard !closers.isEmpty else { return }
        defer { steps += closers.steps }

        let end = segment.upperBound
        var i = segment.lowerBound
        while i < end {
            steps += 1
            guard candidates.count < MathExtractor.maxExpressionCount else { return }
            let zone = mask[i]
            guard zone == 1 || zone >= 3 else { i += 1; continue }
            switch s[i] {
            case MathByte.backslash:
                guard i + 1 < end, MathByte.isASCIIPunctuation(s[i + 1]), mask[i + 1] == zone else {
                    i += 1
                    continue
                }
                i = scanLatex(at: i, zone: zone, container: container, closers: &closers)
            case MathByte.dollar:
                var runEnd = i
                while runEnd < end, s[runEnd] == MathByte.dollar, mask[runEnd] == zone { steps += 1; runEnd += 1 }
                let run = runEnd - i
                if run == 2, let close = closers.doubles.next(zone: zone, from: i + 2),
                   s[(i + 2)..<close].contains(where: { !MathByte.isWhitespace($0) }),
                   !lengthChecker.exceedsLimit(s, i + 2, close) {
                    add(i..<(close + 2), tex: (i + 2)..<close, display: true, container: container)
                    i = close + 2
                } else if run == 1, i + 1 < end, !MathByte.isWhitespace(s[i + 1]),
                          let close = closers.singles.next(zone: zone, from: i + 2),
                          !lengthChecker.exceedsLimit(s, i + 1, close) {
                    add(i..<(close + 1), tex: (i + 1)..<close, display: false, container: container)
                    i = close + 1
                } else {
                    i = runEnd  // `$$` without a closer, or a longer run, stays literal as a whole
                }
            default:
                i += 1
            }
        }
    }

    /// Called at an unescaped backslash followed by punctuation in the same zone.
    private mutating func scanLatex(at start: Int, zone: UInt8, container: Int, closers: inout LineClosers) -> Int {
        let texStart = start + 2
        let display = s[start + 1] == MathByte.openBracket
        let close: Int?
        switch s[start + 1] {
        case MathByte.openParen: close = closers.parens.nextWithinLength(zone: zone, from: texStart, in: s)
        case MathByte.openBracket: close = closers.brackets.nextWithinLength(zone: zone, from: texStart, in: s)
        default: return texStart
        }
        guard let close, hasNonWhitespace(in: texStart..<close) else { return texStart }
        add(start..<(close + 2), tex: texStart..<close, display: display, container: container)
        return close + 2
    }

    private mutating func hasNonWhitespace(in range: Range<Int>) -> Bool {
        for position in range {
            steps += 1
            if !MathByte.isWhitespace(s[position]) { return true }
        }
        return false
    }

    private mutating func add(_ range: Range<Int>, tex: Range<Int>, display: Bool, container: Int) {
        // Never overlap an earlier expression, whatever positions the parser reported.
        if let previous = candidates.last, range.lowerBound < (previous.fence?.closingLine.upperBound ?? previous.range.upperBound) {
            return
        }
        candidates.append(Candidate(container: container, range: range,
                                    tex: String(decoding: s[tex], as: UTF8.self), display: display, fence: nil))
    }
}
