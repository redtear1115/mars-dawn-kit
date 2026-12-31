import CryptoKit
import Foundation

/// A pure-value list of top-level rendered blocks for one version of a Markdown document,
/// allowing the host to send only changed blocks to the preview page.
public struct BlockModel: Sendable, Equatable {
    /// The top-level block category, used to keep stable IDs across in-place edits.
    public struct Kind: RawRepresentable, Hashable, Sendable {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public static let frontMatter = Kind(rawValue: "frontMatter")
        public static let heading = Kind(rawValue: "heading")
        public static let paragraph = Kind(rawValue: "paragraph")
        public static let codeBlock = Kind(rawValue: "codeBlock")
        public static let mermaid = Kind(rawValue: "mermaid")
        public static let math = Kind(rawValue: "math")
        public static let table = Kind(rawValue: "table")
        public static let list = Kind(rawValue: "list")
        public static let blockQuote = Kind(rawValue: "blockQuote")
        public static let callout = Kind(rawValue: "callout")
        public static let html = Kind(rawValue: "html")
        public static let thematicBreak = Kind(rawValue: "thematicBreak")
        public static let tableOfContents = Kind(rawValue: "tableOfContents")
        public static let footnotes = Kind(rawValue: "footnotes")
        public static let sourceFallback = Kind(rawValue: "sourceFallback")
        public static let other = Kind(rawValue: "other")
    }

    /// One top-level block of the rendered page, with line numbers stored relative to `startLine`.
    public struct Block: Sendable, Equatable, Identifiable {
        public let id: Int
        public let kind: Kind
        /// Identifies the block's content regardless of where it stands: the first 16 bytes of the
        /// SHA-256 of `template`, as 32 lowercase hex characters.
        public let contentHash: String
        /// 1-based file line where the block begins, or `nil` when it has no source line (footnotes).
        public let startLine: Int?
        /// The HTML with each source line as a `LinePlaceholder` relative to `startLine`.
        let template: String

        /// The block's HTML as it stands in the whole document.
        public var html: String { LinePlaceholder.expand(template, startLine: startLine) }
    }

    /// Why the host must use the whole-document update instead of a block patch.
    public enum FullUpdateReason: Sendable, Equatable {
        /// A block contains markup outside the allow-list that `RawHTMLBalance` can prove
        /// self-contained (for example unclosed or mismatched tags, elements such as `svg`,
        /// `math`, `noscript`, `form`, `script` or `style`, implied end tags, or irregular
        /// tables), so it may parse differently on its own than inside the whole document.
        case unbalancedRawHTML
        /// The source holds U+0000, which block mode reserves for its line placeholders.
        case reservedCharacter
    }

    /// Empty when `fullUpdateReason == .reservedCharacter`.
    public let blocks: [Block]
    public let language: String?
    public let fallback: MarkdownRenderer.FallbackReason?
    public let fullUpdateReason: FullUpdateReason?
    public let lineCount: Int
    /// 32 lowercase hex characters of SHA-256 over every block's `contentHash` and `startLine`.
    public let revision: String

    private let nextID: Int
    private let fallbackHTML: String?

    /// The whole HTML fragment, byte-identical to `MarkdownRenderer.render(markdown, options:)`,
    /// including the content language marker when `language != nil`.
    public var html: String {
        if let fallbackHTML { return fallbackHTML }
        var output = language.map { ContentLanguage.markerHTML($0) } ?? ""
        for block in blocks { output += block.html }
        return output
    }

    /// Renders `markdown` into a `BlockModel` on a parsing worker, blocking until done.
    public init(markdown: String, options: MarkdownRenderer.Options = .init(), previous: BlockModel? = nil) {
        self = MarkdownParsing.onWorker { Self(onWorker: markdown, options: options, previous: previous) }
    }

    /// Builds a `BlockModel` without blocking the caller. Returns `nil` if cancelled before starting.
    public static func make(
        markdown: String,
        options: MarkdownRenderer.Options = .init(),
        previous: BlockModel? = nil
    ) async -> BlockModel? {
        await MarkdownParsing.onWorker { Self(onWorker: markdown, options: options, previous: previous) }
    }

    private init(onWorker markdown: String, options: MarkdownRenderer.Options, previous: BlockModel?) {
        let lines = LineIndex(markdown).lineCount
        if markdown.utf8.contains(0) {
            let rendered = MarkdownRenderer.renderResult(markdown, options: options)
            let tooLarge = options.parseLimits.maxBytes.map { markdown.utf8.count > $0 } ?? false
            blocks = []
            language = tooLarge ? nil : ContentLanguage.detect(markdown: markdown)
            fallback = rendered.fallback
            fullUpdateReason = .reservedCharacter
            lineCount = lines
            revision = Self.computeRevision(for: [])
            nextID = previous?.nextID ?? 1
            fallbackHTML = rendered.html
            return
        }

        let rendered = MarkdownRenderer.renderUnits(markdown, options: options)
        let hashes = rendered.units.map { Self.contentHash(of: $0.html) }
        let (assignedBlocks, updatedNextID) = Self.assignIDs(
            units: rendered.units,
            hashes: hashes,
            previous: previous
        )
        let unbalanced = rendered.units.contains { !RawHTMLBalance.isSelfContained($0.html) }

        blocks = assignedBlocks
        language = rendered.language
        fallback = rendered.fallback
        fullUpdateReason = unbalanced ? .unbalancedRawHTML : nil
        lineCount = lines
        revision = Self.computeRevision(for: assignedBlocks)
        nextID = updatedNextID
        fallbackHTML = nil
    }

    /// Builds a patch transforming `previous` into `self`.
    ///
    /// Only meaningful when `fullUpdateReason == nil`: when `fullUpdateReason != nil`, the host
    /// must send `html` through the whole-document update path instead of a block patch.
    public func patch(from previous: BlockModel?) -> BlockPatch {
        guard let base = previous, base.fullUpdateReason == nil else {
            return BlockPatch(
                baseRevision: nil,
                revision: revision,
                language: language,
                lineCount: lineCount,
                operations: blocks.map { .insert($0) }
            )
        }

        struct MatchKey: Hashable {
            let contentHash: String
            let hasLine: Bool
        }

        var queues: [MatchKey: [Int]] = [:]
        queues.reserveCapacity(base.blocks.count)
        for (index, block) in base.blocks.enumerated() {
            let key = MatchKey(contentHash: block.contentHash, hasLine: block.startLine != nil)
            queues[key, default: []].append(index)
        }
        var heads: [MatchKey: Int] = [:]
        var operations: [BlockPatch.Operation] = []
        operations.reserveCapacity(blocks.count)

        for block in blocks {
            let key = MatchKey(contentHash: block.contentHash, hasLine: block.startLine != nil)
            if let queue = queues[key] {
                let head = heads[key, default: 0]
                if head < queue.count {
                    let prevIndex = queue[head]
                    heads[key] = head + 1
                    let delta: Int
                    if let newLine = block.startLine, let oldLine = base.blocks[prevIndex].startLine {
                        delta = newLine - oldLine
                    } else {
                        delta = 0
                    }
                    if case .keep(let from, let count, let existingDelta) = operations.last,
                       prevIndex == from + count,
                       delta == existingDelta {
                        operations[operations.count - 1] = .keep(from: from, count: count + 1, lineDelta: existingDelta)
                    } else {
                        operations.append(.keep(from: prevIndex, count: 1, lineDelta: delta))
                    }
                    continue
                }
            }
            operations.append(.insert(block))
        }

        return BlockPatch(
            baseRevision: base.revision,
            revision: revision,
            language: language,
            lineCount: lineCount,
            operations: operations
        )
    }

    public static func == (lhs: BlockModel, rhs: BlockModel) -> Bool {
        lhs.blocks == rhs.blocks
            && lhs.language == rhs.language
            && lhs.fallback == rhs.fallback
            && lhs.fullUpdateReason == rhs.fullUpdateReason
            && lhs.lineCount == rhs.lineCount
            && lhs.revision == rhs.revision
            && lhs.fallbackHTML == rhs.fallbackHTML
    }

    // MARK: Internals

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private static func shortHex(_ digest: SHA256.Digest) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(32)
        var count = 0
        for byte in digest {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
            count += 1
            if count == 16 { break }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func contentHash(of html: String) -> String {
        shortHex(SHA256.hash(data: Data(html.utf8)))
    }

    private static func computeRevision(for blocks: [Block]) -> String {
        var hasher = SHA256()
        for block in blocks {
            let linePart = block.startLine.map(String.init) ?? "-"
            hasher.update(data: Data("\(block.contentHash):\(linePart)\n".utf8))
        }
        return shortHex(hasher.finalize())
    }

    private static func assignIDs(
        units: [MarkdownRenderer.RenderedUnit],
        hashes: [String],
        previous: BlockModel?
    ) -> (blocks: [Block], nextID: Int) {
        guard let previous else {
            let blocks = units.enumerated().map { index, unit in
                Block(id: index + 1, kind: unit.kind, contentHash: hashes[index], startLine: unit.startLine, template: unit.html)
            }
            return (blocks, units.count + 1)
        }

        let prev = previous.blocks
        var nextID = previous.nextID
        var byHash: [String: [Int]] = [:]
        byHash.reserveCapacity(prev.count)
        for (index, block) in prev.enumerated() {
            byHash[block.contentHash, default: []].append(index)
        }
        var heads: [String: Int] = [:]
        var matched = [Int?](repeating: nil, count: units.count)
        var usedPrev = [Bool](repeating: false, count: prev.count)

        // (a) Match identical content hashes earliest-first.
        for index in units.indices {
            let hash = hashes[index]
            guard let queue = byHash[hash] else { continue }
            let head = heads[hash, default: 0]
            if head < queue.count {
                let prevIndex = queue[head]
                heads[hash] = head + 1
                matched[index] = prevIndex
                usedPrev[prevIndex] = true
            }
        }

        // (b) In-place edits keep the ID of the immediately following unused previous block of the same kind.
        for index in units.indices where matched[index] == nil {
            let candidate: Int?
            if index == 0 {
                candidate = 0
            } else if let preceding = matched[index - 1] {
                candidate = preceding + 1
            } else {
                candidate = nil
            }
            if let candidate, candidate < prev.count, !usedPrev[candidate], prev[candidate].kind == units[index].kind {
                matched[index] = candidate
                usedPrev[candidate] = true
            }
        }

        // (c) Assign matched IDs or allocate fresh monotonically increasing ones.
        var blocks: [Block] = []
        blocks.reserveCapacity(units.count)
        for index in units.indices {
            let id: Int
            if let prevIndex = matched[index] {
                id = prev[prevIndex].id
            } else {
                id = nextID
                nextID += 1
            }
            let unit = units[index]
            blocks.append(Block(id: id, kind: unit.kind, contentHash: hashes[index], startLine: unit.startLine, template: unit.html))
        }
        return (blocks, nextID)
    }

}

/// How a block's HTML holds a source line until the block is placed: ` <NUL>line="R"`, R counted
/// from the block's first line. The renderer never writes U+0000 otherwise (the parser turns it
/// into U+FFFD, and a source holding it is not block-rendered), so a document's own text can't be
/// taken for one.
enum LinePlaceholder {
    static func attribute(_ relative: Int) -> String {
        " \u{0}line=\"\(relative)\""
    }

    /// `template` with every placeholder written as `data-line="<startLine + R>"`. Works on the
    /// UTF-8, so a large block is not walked by grapheme.
    static func expand(_ template: String, startLine: Int?) -> String {
        guard template.utf8.contains(0) else { return template }
        let parts = template.utf8.split(separator: 0, omittingEmptySubsequences: false)
        var html: [UInt8] = []
        html.reserveCapacity(template.utf8.count + parts.count * 4)
        for (index, part) in parts.enumerated() {
            // After a NUL: `line="R"`, then the rest of the page.
            let pieces = part.split(separator: UInt8(ascii: "\""), maxSplits: 2, omittingEmptySubsequences: false)
            guard index > 0, pieces.count == 3, let relative = Int(String(decoding: pieces[1], as: UTF8.self)) else {
                html += part
                continue
            }
            html += "data-line=\"\((startLine ?? 0) + relative)\"".utf8
            html += pieces[2]
        }
        return String(decoding: html, as: UTF8.self)
    }
}

/// An incremental diff from one `BlockModel` revision to the next, consumed by `preview.js`.
public struct BlockPatch: Sendable, Equatable {
    public enum Operation: Sendable, Equatable {
        /// Reuses `count` consecutive blocks of the base starting at `from`, shifting lines by `lineDelta`.
        case keep(from: Int, count: Int, lineDelta: Int)
        /// Inserts a freshly rendered block.
        case insert(BlockModel.Block)
    }

    /// Expected revision on the page, or `nil` to replace whatever the page currently holds.
    public let baseRevision: String?
    public let revision: String
    public let language: String?
    public let lineCount: Int
    public let operations: [Operation]
}
