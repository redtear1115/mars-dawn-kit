import Foundation
import Markdown
import os
import cmark_gfm
import cmark_gfm_extensions

// swift-markdown converts cmark's tree into Swift nodes recursively, and every visitor and
// walker over those nodes recurses too. Deeply nested input (`>>>>…`, nested emphasis,
// nested images, indented lists) therefore overflows small stacks: the 512 KB of a
// cooperative-pool thread, or a test runner's worker thread. This file is the only place
// in the package that parses Markdown into nodes, and it does so under two guards:
//
// 1. A depth and size pre-scan with cmark-gfm's own C parser, configured exactly as
//    swift-markdown configures it, walked without recursion. Input nested past
//    `ParseLimits.maxDepth`, or with more than `ParseLimits.maxNodes` nodes, is never turned
//    into Swift nodes. The pre-scan feeds cmark in fixed-size chunks and stops as soon as the
//    blocks built so far already prove the budget is exceeded (`CMarkDepthScan`), so a
//    document whose excess is in blocks over many lines never gets its whole cmark tree.
// 2. Before that, a linear scan of the source bounds what cmark's table extension would
//    build and how long it would take (see `TableCostBound`), so hostile tables are refused
//    before cmark sees them.
// 3. The parse and every walk over its nodes run on a dedicated thread with a 64 MB stack.
//    That thread gives stack headroom; it is not crash isolation.

/// Limits applied before a document is parsed.
public struct ParseLimits: Sendable, Equatable {
    /// The deepest nesting any caller may allow.
    ///
    /// Stack budget, measured 2026-09-17 (Apple silicon, macOS 26.6, Swift 6.4, swift-markdown
    /// 0.8.0): the smallest worker stack on which `MarkdownRenderer` parses, renders and
    /// releases the deepest accepted input (pre-scan depth 252-254), for each nesting shape
    /// in `MarkdownNestingTests` plus quotes around nested images. Searched in 16 KB steps.
    /// - DEBUG: 368-432 KB (about 1.5 KB per level), so 64 MB is a 150x margin.
    /// - Release: 224 KB (images) to 2,032 KB (inline attributes, emphasis), up to 8 KB per
    ///   level because of inlining, so 64 MB is a 32x margin (it would hold about 8,000 levels).
    /// Both are well past the required 4x. Bodies with bigger frames per level (walkers,
    /// rewriters) eat into that margin, so re-measure when adding one.
    ///
    /// Re-measured 2026-09-18 (same machine), when `TextStatistics`, `DocumentOutline` and
    /// `MathExtractor` moved onto the worker, by `StackMarginTests`: it paints the worker's
    /// unused stack and reads back how far the deepest call reached, which is a direct
    /// measurement rather than a search, and lands within a frame of the numbers above.
    /// The deepest accepted input of each shape, with math, a heading and a table appended:
    /// - DEBUG: 377-421 KB for the renderer alone, 382-425 KB with all four; margin 154x.
    /// - Release: 232-2,040 KB alone, 234-2,042 KB with all four; margin 32.1x.
    /// The three new walkers add 1-5 KB, not a multiple: the outline's walk and the
    /// extractor's are explicit-stack, the statistics visitor recurses but with smaller
    /// frames than `HTMLVisitor`, and the deepest call is still swift-markdown's own
    /// recursive conversion of the cmark tree.
    public static let depthCeiling = 256

    /// Documents whose tree (the document node counts as 1) plus two levels of headroom
    /// is deeper than this are rejected. Clamped to `1...depthCeiling`.
    public let maxDepth: Int
    /// Documents larger than this many UTF-8 bytes are rejected (`.tooLarge`), before anything
    /// else looks at them. `nil` means no limit.
    public let maxBytes: Int?

    /// The default byte cap: 16 MiB (16,777,216 UTF-8 bytes).
    ///
    /// The node budget bounds what a document becomes, but not every part of it can be stopped
    /// early: cmark builds inline nodes only once the whole source is in, and a single line is
    /// processed in one step. This cap bounds those too, by the size of the input. It sits far
    /// above any document the node budget accepts (about 2.4 MB at the densest), so it only
    /// decides for documents that would be refused anyway, sooner and at a known cost.
    public static let defaultMaxBytes = 16_777_216

    /// The default node budget.
    ///
    /// Measured 2026-09-17 (release build, Apple silicon, macOS 26.6): parsing and rendering
    /// costs about 1.35 µs and 450 bytes per node. A table padded to 537,000 nodes renders in
    /// 0.72 s with a 245 MB peak; 1,070,000 nodes take 1.45 s and 479 MB. Ordinary Markdown
    /// has 20-45 nodes per KB (a 1 MB document is about 200,000 nodes and renders in 0.34 s),
    /// and a 10,000 x 10 table is 210,000 nodes (0.31 s, 102 MB). 500,000 nodes keeps the
    /// worst case near 0.7 s and 250 MB, and admits dense documents up to about 2.4 MB.
    public static let defaultMaxNodes = 500_000

    /// Documents that would have more nodes than this (table cells included) are rejected.
    /// At least 1.
    public let maxNodes: Int

    /// `maxBytes` defaults to `defaultMaxBytes`; pass `nil` explicitly for no byte limit.
    public init(maxDepth: Int = ParseLimits.depthCeiling, maxBytes: Int? = ParseLimits.defaultMaxBytes, maxNodes: Int = ParseLimits.defaultMaxNodes) {
        self.maxDepth = min(max(maxDepth, 1), Self.depthCeiling)
        self.maxBytes = maxBytes.map { max($0, 0) }
        self.maxNodes = max(maxNodes, 1)
    }

    public static let `default` = ParseLimits()
}

/// The result of a guarded parse, handed to a `MarkdownParsing.withDocument` body.
///
/// Not `Sendable`: swift-markdown's nodes aren't. An outcome is created and consumed on the
/// parsing worker only, and must not escape the body.
public enum ParseOutcome {
    /// The parsed document.
    case document(Document)
    /// The input nests `depth` levels deep, past the limit; it was not parsed.
    case tooDeep(depth: Int)
    /// The input is larger than `ParseLimits.maxBytes`; it was not parsed.
    case tooLarge
    /// The input would have more than `ParseLimits.maxNodes` nodes, or its tables would take
    /// too long to build; it was not parsed.
    case tooComplex
}

@available(*, unavailable, message: "Parsed nodes must stay on the parsing worker")
extension ParseOutcome: Sendable {}

/// Guarded Markdown parsing.
///
/// Each call parses `source` and runs `body` on a dedicated worker thread with a 64 MB
/// stack, then hands back only the body's `Sendable` result. At most two workers run at a
/// time; further calls wait for a free slot. The document and all of its nodes are released
/// on the worker before the result is returned, so nodes never reach the calling thread.
///
/// A `withDocument` call made from inside a body runs inline on the same worker.
public enum MarkdownParsing {
    /// Stack size of each worker thread.
    static let workerStackSize = 64 << 20
    /// How many workers may run at once.
    static let workerSlots = 2
    static let sharedGate = WorkerGate(slots: workerSlots)

    /// Whether the current thread is a parsing worker (and so may parse).
    static var isOnWorker: Bool {
        pthread_getspecific(workerKey) != nil
    }

    /// Parses `source` and runs `body` with the outcome on a parsing worker, blocking the
    /// calling thread until it finishes.
    ///
    /// Not for Swift concurrency contexts: it blocks the calling thread while it waits for a
    /// worker slot and for the body. Use the `async` overload there.
    public static func withDocument<T: Sendable>(
        _ source: String,
        options: ParseLimits = .default,
        _ body: @escaping @Sendable (ParseOutcome) -> T
    ) -> T {
        withDocument(source, options: options, gate: sharedGate, body)
    }

    /// Parses `source` and runs `body` with the outcome on a parsing worker, suspending
    /// (without blocking a thread) until a worker slot is free and the body has finished.
    ///
    /// Returns `nil` only if the task was cancelled before the body started; the body then
    /// never runs. A body that has started can't be stopped: it runs to completion and its
    /// result is returned even if the task was cancelled meanwhile.
    public static func withDocument<T: Sendable>(
        _ source: String,
        options: ParseLimits = .default,
        _ body: @escaping @Sendable (ParseOutcome) -> T
    ) async -> T? {
        await withDocument(source, options: options, gate: sharedGate, body)
    }

    /// Runs `body` on a parsing worker, suspending (without blocking a thread) until a worker
    /// slot is free and the body has finished.
    ///
    /// For a caller that parses more than once and can only decide what to parse next after
    /// the first parse: the renderer, which lifts the math out of a body before parsing it.
    /// `withDocument` calls inside `body` see `isOnWorker` and run inline, so the whole
    /// sequence takes one slot between them and the caller's thread is never blocked.
    ///
    /// Returns `nil` only if the task was cancelled before the body started.
    static func onWorker<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T? {
        await onWorker(gate: sharedGate, body)
    }

    /// Runs the whole body in one worker slot, blocking the caller if it is off-worker.
    static func onWorker<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T {
        onWorker(gate: sharedGate, body)
    }

    static func withDocument<T: Sendable>(
        _ source: String,
        options: ParseLimits = .default,
        reuseInSession: Bool,
        _ body: @escaping @Sendable (ParseOutcome) -> T
    ) -> T {
        if reuseInSession, let session = ParseSession.current {
            return body(session.documents.value(for: source, options: options) {
                parseChecked(source, limits: options)
            })
        }
        return withDocument(source, options: options, gate: sharedGate, body)
    }

    // MARK: Internals

    static func withDocument<T: Sendable>(
        _ source: String,
        options: ParseLimits,
        gate: WorkerGate,
        stackSize: Int = workerStackSize,
        _ body: @escaping @Sendable (ParseOutcome) -> T
    ) -> T {
        onWorker(gate: gate, stackSize: stackSize) { parseAndRun(source, options, body) }
    }

    private static func onWorker<T: Sendable>(
        gate: WorkerGate,
        stackSize: Int = workerStackSize,
        _ body: @escaping @Sendable () -> T
    ) -> T {
        if isOnWorker { return body() }
        let qos = callerQualityOfService(qos_class_self())
        gate.acquireBlocking()
        let result = OSAllocatedUnfairLock<T?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        startWorker(qos: qos, stackSize: stackSize) {
            let value = body()
            result.withLock { $0 = value }
            gate.release()
            done.signal()
        }
        done.wait()
        guard let value = result.withLock({ $0.take() }) else {
            preconditionFailure("The parse worker stores its result before signalling")
        }
        return value
    }

    static func withDocument<T: Sendable>(
        _ source: String,
        options: ParseLimits,
        gate: WorkerGate,
        _ body: @escaping @Sendable (ParseOutcome) -> T
    ) async -> T? {
        await onWorker(gate: gate) { parseAndRun(source, options, body) }
    }

    private static func onWorker<T: Sendable>(
        gate: WorkerGate,
        _ body: @escaping @Sendable () -> T
    ) async -> T? {
        let qos = callerQualityOfService(Task.currentPriority)
        let ticket = gate.register()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                // The gate starts the worker itself when a slot frees up, on the releasing
                // thread. Waiting for this task to be scheduled first could hold a slot idle
                // for as long as the task pool is busy (for example with blocking callers).
                gate.submit(
                    ticket,
                    start: {
                        startWorker(qos: qos) {
                            let value = body()
                            gate.release()
                            continuation.resume(returning: value)
                        }
                    },
                    cancel: {
                        continuation.resume(returning: nil)
                    }
                )
            }
        } onCancel: {
            gate.cancel(ticket)
        }
    }

    /// Runs on the worker. The outcome, and with it every node, is released before returning.
    private static func parseAndRun<T>(
        _ source: String,
        _ options: ParseLimits,
        _ body: (ParseOutcome) -> T
    ) -> T {
        precondition(isOnWorker)
        let result: T
        do {
            let outcome = parseChecked(source, limits: options)
            result = body(outcome)
            withExtendedLifetime(outcome) {}
        }
        return result
    }

    /// The only parse in the package. Worker threads only.
    static func parseChecked(_ source: String, limits: ParseLimits = .default) -> ParseOutcome {
        precondition(isOnWorker, "Markdown is parsed only on a parsing worker")
        switch decide(source, limits: limits) {
        case .tooLarge:
            return .tooLarge
        case .tooComplexTables, .tooComplexEarly, .tooComplexFinal:
            return .tooComplex
        case .tooDeep(let depth):
            return .tooDeep(depth: depth)
        case .accept:
            ParseSession.current?.counts.documentBuilds += 1
            return .document(Document(parsing: source))
        }
    }

    /// Which check decided a document, and on what (test instrumentation, and `parseChecked`'s
    /// own logic). `.tooComplexEarly` is the pre-scan stopping before cmark has the whole
    /// source; `.tooComplexFinal` is the exact count after it.
    enum Decision: Equatable {
        case tooLarge
        case tooComplexTables
        case tooComplexEarly(checkpoint: Int, bound: Int)
        case tooDeep(depth: Int)
        case tooComplexFinal(nodes: Int)
        case accept(depth: Int, nodes: Int)
    }

    /// The checks `parseChecked` makes, in order. Needs no worker: nothing here recurses.
    ///
    /// `chunkSize` and `earlyStop` exist for tests; everywhere else they are the defaults.
    static func decide(
        _ source: String,
        limits: ParseLimits,
        chunkSize: Int = CMarkDepthScan.chunkSize,
        earlyStop: Bool = CMarkInternals.isAudited
    ) -> Decision {
        if let maxBytes = limits.maxBytes, source.utf8.count > maxBytes {
            return .tooLarge
        }
        let tables = TableCostBound.measure(source)
        if tables.cells > limits.maxNodes || tables.work > TableCostBound.maxWork {
            return .tooComplexTables
        }
        let budget = earlyStop ? limits.maxNodes : nil
        ParseSession.current?.counts.preScans += 1
        switch CMarkDepthScan.scan(source, stopAbove: budget, chunkSize: chunkSize) {
        case .stoppedEarly(let checkpoint, let bound):
            return .tooComplexEarly(checkpoint: checkpoint, bound: bound)
        case .measured(let depth, let nodes):
            // swift-markdown adds one level cmark doesn't have (a table body); keep one more spare.
            if depth > limits.maxDepth - 2 {
                return .tooDeep(depth: depth)
            }
            if nodes > limits.maxNodes {
                return .tooComplexFinal(nodes: nodes)
            }
            return .accept(depth: depth, nodes: nodes)
        }
    }

    /// `stackSize` is `workerStackSize` everywhere but `StackMarginTests`, which asks for a
    /// smaller worker to check that the deepest accepted input survives one.
    private static func startWorker(
        qos: QualityOfService,
        stackSize: Int = workerStackSize,
        _ work: @escaping @Sendable () -> Void
    ) {
        let thread = Thread {
            // Any non-nil value marks the thread; nothing is ever read through it.
            pthread_setspecific(workerKey, UnsafeRawPointer(bitPattern: 1))
            work()
        }
        thread.name = "MarsDawnKit.MarkdownParsing"
        thread.stackSize = stackSize
        thread.qualityOfService = qos
        thread.start()
    }

    static func callerQualityOfService(_ qos: qos_class_t) -> QualityOfService {
        qos == QOS_CLASS_USER_INTERACTIVE ? .userInteractive : .userInitiated
    }

    static func callerQualityOfService(_ priority: TaskPriority) -> QualityOfService {
        priority.rawValue >= UInt8(QOS_CLASS_USER_INTERACTIVE.rawValue) ? .userInteractive : .userInitiated
    }
}

private let workerKey: pthread_key_t = {
    var key = pthread_key_t()
    let status = pthread_key_create(&key, nil)
    precondition(status == 0, "pthread_key_create failed: \(status)")
    return key
}()

/// The caches live only for the duration of a worker body.
final class ParseSession {
    struct Counts: Sendable, Equatable {
        var preScans = 0
        var documentBuilds = 0
        var footnoteScans = 0
    }

    final class Cache<Options: Equatable, Value> {
        private var entries: [[UInt8]: [(options: Options, value: Value)]] = [:]
        private let reuse: Bool

        init(reuse: Bool) {
            self.reuse = reuse
        }

        func value(for source: String, options: Options, build: () -> Value) -> Value {
            guard reuse else { return build() }
            let key = Array(source.utf8)
            if let entry = entries[key]?.first(where: { $0.options == options }) {
                return entry.value
            }
            let value = build()
            entries[key, default: []].append((options, value))
            return value
        }
    }

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        let status = pthread_key_create(&key, nil)
        precondition(status == 0, "pthread_key_create failed: \(status)")
        return key
    }()

    static var current: ParseSession? {
        pthread_getspecific(key).map { Unmanaged<ParseSession>.fromOpaque($0).takeUnretainedValue() }
    }

    let documents: Cache<ParseLimits, ParseOutcome>
    let math: Cache<Bool, MathExtractor.Extraction>
    let footnotes: Cache<[[UInt8]], FootnoteExtractor.ScanResult>
    var counts = Counts()

    private init(reuse: Bool) {
        documents = Cache(reuse: reuse)
        math = Cache(reuse: reuse)
        footnotes = Cache(reuse: reuse)
    }

    static func withSession<T: Sendable>(reuse: Bool = true, _ body: () -> T) -> (T, Counts) {
        precondition(MarkdownParsing.isOnWorker)
        let session = ParseSession(reuse: reuse)
        let previous = pthread_getspecific(key)
        precondition(pthread_setspecific(key, Unmanaged.passUnretained(session).toOpaque()) == 0)
        defer {
            precondition(pthread_setspecific(key, previous) == 0)
            withExtendedLifetime(session) {}
        }
        return (body(), session.counts)
    }
}

// MARK: - Depth pre-scan

/// Measures a document's nesting depth and node count with cmark-gfm directly, without recursion.
///
/// `scan` feeds cmark the source in chunks of `chunkSize` bytes. Between two chunks (a
/// checkpoint) it counts a lower bound on the final node count from the tree built so far, and
/// stops when that bound is over the budget: the parser is freed with `cmark_parser_free` and
/// nothing else, so the rest of the tree, and every inline node, is never built. A document it
/// does not stop goes on through `cmark_parser_finish` on the same parser and is counted exactly,
/// as before; that count, not the bound, decides it.
///
/// The bound (`lowerBound(below:)`) is the number of block nodes reachable from the parser's
/// root, minus every paragraph on the chain of last children from the root. Why every node it
/// counts is still in the finished tree (swift-cmark 0.8.0 and 0.9.0, whose `src/blocks.c` and
/// `extensions/table.c` are byte-for-byte identical; `CMarkInternals` turns this off for any
/// other build):
/// - A checkpoint falls between complete lines: `cmark_parser_feed` processes only whole lines
///   and keeps a trailing partial line in its line buffer. The table row that table.c frees when
///   a line turns out not to be a row (table.c:574) is created and freed within one line, so no
///   checkpoint sees it.
/// - Apart from that row, the block phase removes a node only in `finalize`, which frees a
///   paragraph that held nothing but link reference or `^[…]:` attribute definitions
///   (blocks.c:345-349, 289-305). `finalize` runs only on an open node (it asserts so), and the
///   only open paragraph between two lines is `parser->current`, the deepest node on the chain of
///   last children: a paragraph is opened only as the line's container (blocks.c:1468-1476), and
///   it is closed as soon as a later line adds a block after it or above it, or doesn't continue
///   it. A closed node is never opened again. So every paragraph that can still be freed is on
///   that chain, and it is not counted.
/// - Nothing else unlinks or frees a block: no postprocess hook is attached (table, strikethrough
///   and tasklist have none), footnotes are off, and `cmark_parser_finish`'s inline phase and
///   text consolidation add and merge only inline nodes. Setext headings and table headers
///   change a paragraph's type in place (blocks.c:1236, table.c:481), keeping the node; a table
///   header may insert a paragraph before the table (table.c:416), adding one.
/// - Inline nodes count zero: none exist before `cmark_parser_finish`, and the text nodes it
///   makes are consolidated before the exact count (blocks.c:1573).
/// So the counted nodes are distinct nodes of the final tree, and the bound is at most its count.
/// A lazy continuation line, or a line that a fenced code block, an HTML block or indented code
/// swallows, adds no node and so cannot lower the bound below anything already counted.
///
/// A single line cannot be interrupted (cmark processes it in one call, and the final
/// unterminated line inside `cmark_parser_finish`), so a document whose excess is on one line
/// (`>>>>…`, `- - - …`) is built whole, as before, and refused by the exact count or depth. The
/// byte cap (`ParseLimits.defaultMaxBytes`) bounds those.
enum CMarkDepthScan {
    /// Bytes fed between two checkpoints. Fixed, so the checkpoints don't depend on the content.
    /// At 1 MiB a document under it is fed in one piece, exactly as before, and a 16 MiB one
    /// has 15 checkpoints; the bound is a walk over at most the budget plus one chunk's blocks.
    static let chunkSize = 1 << 20

    enum Result: Equatable {
        /// The finished tree: the depth of its deepest node (the document node counts as 1) and
        /// its number of nodes. Both `Int.max` if cmark fails to allocate.
        case measured(depth: Int, nodes: Int)
        /// Stopped at checkpoint `checkpoint` (1-based: after `checkpoint` chunks) with a lower
        /// bound `bound` over the budget.
        case stoppedEarly(checkpoint: Int, bound: Int)
    }

    /// The depth of the deepest node, counting the document node as 1.
    static func maximumDepth(of source: String) -> Int {
        measure(source).depth
    }

    /// The depth of the deepest node (the document node counts as 1) and the number of nodes,
    /// with no budget: the whole source in one feed, as swift-markdown parses it.
    /// Both are `Int.max` if cmark fails to allocate, so a failure is always rejected.
    static func measure(_ source: String) -> (depth: Int, nodes: Int) {
        guard case .measured(let depth, let nodes) = scan(source, stopAbove: nil, chunkSize: .max) else {
            preconditionFailure("A scan with no budget never stops early")
        }
        return (depth, nodes)
    }

    /// Feeds `source` in `chunkSize`-byte chunks. With a `stopAbove` budget, stops at the first
    /// checkpoint whose lower bound is over it; `onCheckpoint` sees every checkpoint's bound
    /// (tests), and `stopAtCheckpoint` stops at that checkpoint whatever its bound (tests).
    static func scan(
        _ source: String,
        stopAbove budget: Int?,
        chunkSize: Int = chunkSize,
        onCheckpoint: ((_ checkpoint: Int, _ bound: Int) -> Void)? = nil,
        stopAtCheckpoint: Int? = nil
    ) -> Result {
        precondition(chunkSize > 0)
        var copy = source
        return copy.withUTF8 { bytes in
            scan(bytes: bytes, stopAbove: budget, chunkSize: chunkSize, onCheckpoint: onCheckpoint,
                 stopAtCheckpoint: stopAtCheckpoint)
        }
    }

    private static func scan(
        bytes: UnsafeBufferPointer<UInt8>,
        stopAbove budget: Int?,
        chunkSize: Int,
        onCheckpoint: ((_ checkpoint: Int, _ bound: Int) -> Void)?,
        stopAtCheckpoint: Int?
    ) -> Result {
        // The same setup as swift-markdown's MarkupParser.parseString (swift-markdown 0.8.0):
        // TABLE_SPANS | SMART | SOURCEPOS; table, strikethrough and tasklist; fed by length.
        cmark_gfm_core_extensions_ensure_registered()
        let options = CMARK_OPT_TABLE_SPANS | CMARK_OPT_SMART | CMARK_OPT_SOURCEPOS
        guard let parser = cmark_parser_new(options) else { return .measured(depth: .max, nodes: .max) }
        // On every path, early stop included, this is the only call that frees the parser and the
        // tree under it: never `cmark_parser_finish` on a stop, and never the root by hand first.
        defer { cmark_parser_free(parser) }
        cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension("table"))
        cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension("strikethrough"))
        cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension("tasklist"))

        // Never a zero-length chunk (blocks.c:751 reads the first byte after a trailing `\r`): an
        // empty source isn't fed at all, which leaves the parser exactly as feeding nothing would.
        if let base = bytes.baseAddress, !bytes.isEmpty {
            let start = UnsafeRawPointer(base).assumingMemoryBound(to: CChar.self)
            var offset = 0
            var checkpoint = 0
            while offset < bytes.count {
                let length = min(chunkSize, bytes.count - offset)
                cmark_parser_feed(parser, start + offset, length)
                offset += length
                // A checkpoint between two chunks; after the last one, the exact count decides.
                guard offset < bytes.count, budget != nil || onCheckpoint != nil || stopAtCheckpoint != nil else { continue }
                checkpoint += 1
                let bound = CMarkInternals.lowerBound(of: parser)
                onCheckpoint?(checkpoint, bound)
                if let budget, bound > budget {
                    return .stoppedEarly(checkpoint: checkpoint, bound: bound)
                }
                if checkpoint == stopAtCheckpoint {
                    return .stoppedEarly(checkpoint: checkpoint, bound: bound)
                }
            }
        }

        guard let root = cmark_parser_finish(parser) else { return .measured(depth: .max, nodes: .max) }
        defer { cmark_node_free(root) }
        guard let iterator = cmark_iter_new(root) else { return .measured(depth: .max, nodes: .max) }
        defer { cmark_iter_free(iterator) }

        // Leaves get only an ENTER event and empty containers get ENTER then EXIT, so only
        // nodes with children open a level.
        var open = 0
        var deepest = 0
        var nodes = 0
        while true {
            switch cmark_iter_next(iterator) {
            case CMARK_EVENT_ENTER:
                nodes += 1
                deepest = max(deepest, open + 1)
                if cmark_node_first_child(cmark_iter_get_node(iterator)) != nil {
                    open += 1
                }
            case CMARK_EVENT_EXIT:
                if cmark_node_first_child(cmark_iter_get_node(iterator)) != nil {
                    open -= 1
                }
            case CMARK_EVENT_DONE:
                return .measured(depth: deepest, nodes: nodes)
            default:
                return .measured(depth: .max, nodes: .max)
            }
        }
    }
}

// MARK: - cmark internals

/// The one place the pre-scan reads cmark-gfm's internals: `cmark_parser.root`, the tree under
/// construction, which the public API only hands out from `cmark_parser_finish`. Everything else
/// goes through public functions.
///
/// `lowerBound(below:)`'s proof (see `CMarkDepthScan`) was made by reading swift-cmark 0.8.0
/// (`924936d0`) and re-verified on 0.9.0 (`08ddb528`, kit #179: `0.8.0...0.9.0` is commits
/// `5a94b0de` and `5698f9ff`, merge `08ddb528`, which change only `src/html.c` +2/-2 and leave
/// `src/blocks.c` and `extensions/table.c` byte-for-byte identical), so the early stop runs only
/// when `isAudited` says this is that cmark-gfm; otherwise the pre-scan counts every document
/// exactly, as it did before. No runtime check can tell swift-cmark 0.8.0 from 0.9.0, whose C
/// sources differ in one string literal's spelling and compile to the same code, so `isAudited`
/// checks what a different cmark-gfm would most likely change: the version string, the layout of
/// the struct it reads, and the node counts of a few documents chosen to exercise what the proof
/// relies on. It does not detect a behaviour change that leaves all three alone.
/// `CMarkVersionPinTests` fails when the package resolves any swift-cmark other than 0.9.0, and
/// RELEASING.md says a bump means redoing the audit.
enum CMarkInternals {
    /// What `isAudited` compares, recorded from swift-cmark 0.9.0 (08ddb528, identical here to
    /// 0.8.0 924936d0) on 64-bit Apple platforms.
    struct Fingerprint: Equatable {
        var version: String
        var parserSize: Int
        var rootOffset: Int?
        var probeNodes: [Int]
        /// Whether, fed one byte at a time, every probe's bound stays at or under its exact count.
        var probeBoundsHold: Bool

        static let audited = Fingerprint(
            version: "0.29.0.gfm.13", parserSize: 176, rootOffset: 16, probeNodes: probeNodeCounts, probeBoundsHold: true
        )

        static var current: Fingerprint {
            Fingerprint(
                version: String(cString: cmark_version_string()),
                parserSize: MemoryLayout<cmark_parser>.size,
                rootOffset: MemoryLayout<cmark_parser>.offset(of: \cmark_parser.root),
                probeNodes: probes.map { CMarkDepthScan.measure($0).nodes },
                probeBoundsHold: probes.allSatisfy { probe in
                    let exact = CMarkDepthScan.measure(probe).nodes
                    var holds = true
                    _ = CMarkDepthScan.scan(probe, stopAbove: nil, chunkSize: 1) { _, bound in
                        holds = holds && bound <= exact
                    }
                    return holds
                }
            )
        }
    }

    /// Documents whose exact node counts are part of the fingerprint: reference and attribute
    /// definitions that empty a paragraph, setext headings, a table with an inserted paragraph,
    /// task lists, lazy lines, fences, HTML and a footnote-like definition.
    static let probes: [String] = [
        "[a]: /u\n[b]: /v\n\n[a] [b]\n",
        "^[a]: (k: v)\n\npara ^[a](k: v)\n",
        "[a]: /u\n===\n\nSetext\n---\n",
        "lead\n| a | b |\n|---|:-:|\n| 1 | 2 |\n| 3 |\n",
        "- [ ] task\n- [x] done\n  > quote\nlazy\n",
        "```\n- a\n> b\n```\n<div>\n- c\n</div>\n\n    code\n",
        "Term[^1]\n\n[^1]: note\n",
    ]
    static let probeNodeCounts = [7, 5, 5, 18, 13, 4, 5]

    /// Whether this process's cmark-gfm matches `Fingerprint.audited`. Computed once.
    static let isAudited: Bool = matches(.current, audited: .audited)

    static func matches(_ current: Fingerprint, audited: Fingerprint) -> Bool {
        current == audited
    }

    /// A lower bound on the final node count, from the tree under construction: block nodes
    /// reachable from the root, minus every paragraph on the chain of last children.
    static func lowerBound(of parser: UnsafeMutablePointer<cmark_parser>) -> Int {
        guard let root = parser.pointee.root else { return 0 }
        return lowerBound(below: root)
    }

    static func lowerBound(below root: UnsafeMutablePointer<cmark_node>) -> Int {
        var count = 0
        var node = root
        // Pre-order, without recursion or allocation, descending only through blocks.
        walk: while true {
            if isBlock(node) {
                count += 1
                if let child = cmark_node_first_child(node) {
                    node = child
                    continue
                }
            }
            while node != root {
                if let next = cmark_node_next(node) {
                    node = next
                    continue walk
                }
                guard let parent = cmark_node_parent(node) else { break walk }
                node = parent
            }
            break
        }
        var tip: UnsafeMutablePointer<cmark_node>? = root
        while let current = tip {
            if cmark_node_get_type(current) == CMARK_NODE_PARAGRAPH {
                count -= 1
            }
            tip = cmark_node_last_child(current)
        }
        return count
    }

    private static func isBlock(_ node: UnsafeMutablePointer<cmark_node>) -> Bool {
        (UInt32(cmark_node_get_type(node).rawValue) & UInt32(CMARK_NODE_TYPE_MASK)) == UInt32(CMARK_NODE_TYPE_BLOCK)
    }
}

// MARK: - Table cost bound

/// An upper bound, from the source alone, on what cmark-gfm's table extension (swift-cmark
/// 0.8.0 / 0.9.0, extensions/table.c) builds and on its two superlinear loops. Linear in the source.
///
/// cmark would otherwise be the problem itself: it pads every table row to the header's
/// width (up to 524,288 padded cells per table), so 28 tables of 128 columns and 4,200
/// one-cell rows (243 KB) make 15 million nodes and take 1.5 s and 3.7 GB inside cmark alone.
/// Two table loops are quadratic besides: each empty cell (`||`) scans the cells before it
/// in its row (a 63 KB row of pipes takes 1.7 s), and each row-span marker cell (`^`) walks
/// up through the marker rows above it (2,000 rows of 64 markers, 250 KB, take 13 s).
///
/// What the bound relies on, all from table.c and blocks.c:
/// - cmark reads lines ended by `\n`, `\r\n` or `\r`. A line of only spaces and tabs is
///   blank and ends any table. So a table's delimiter row, its body rows and the paragraph
///   that holds its header all lie in one run of consecutive non-blank lines.
/// - A delimiter row is one line whose tail (after container markers) is
///   `|? marker (| marker)* |? spacechar*`, with markers made of spaces, tabs, `:` and `-`.
///   So its column count is at most 1 + the pipes in the line's trailing run of
///   `| - : space tab \v \f`, and that run holds a `-`.
/// - The header has as many columns as the delimiter row, and every body row gets exactly
///   that many cells, so a line after a delimiter candidate has at most as many cells as the
///   widest candidate before it in its run. The header row's cells are counted at the
///   delimiter line.
/// - A row is parsed cell by cell, and the cells start over on each line. A row with `p`
///   pipes has at most `p + 1` cells, and its empty-cell loop runs at most `(p + 1)^2 / 2`
///   times. A line is parsed as a row at most three times (a failed continuation check, then
///   twice as part of a header paragraph; or a continuation check and a row), so each line in
///   a run with a delimiter candidate is charged `2 (p + 1)^2`.
/// - A marker cell is exactly `^` after trimming, so it is followed, past spaces, tabs, `\v`
///   and `\f`, by a pipe or the end of the line; each such `^` is counted. A marker's walk
///   goes up one row per step while the cell above is a marker, so through at most the lines
///   directly above it that hold a counted `^` (the delimiter row holds none) plus the header,
///   and each step finds the cell by walking the row, at most (columns + 1) cells.
/// - A paragraph is tried as a table header at most once (cmark marks it visited when that
///   fails), except where cmark can't turn a paragraph into a table, which can't happen in the
///   containers swift-markdown enables.
///
/// `MarkdownNestingTests` and `TableBudgetTests` check the cell bound against cmark's real
/// counts over a corpus and generated tables.
enum TableCostBound {
    /// The largest `work` accepted.
    ///
    /// Measured 2026-09-17 (release, Apple silicon): cmark spends 0.13-0.2 ns per unit of
    /// empty-cell work and 0.8-1.6 ns per unit of row-span work, so this limit keeps those
    /// loops under about 0.05 s and 0.4 s. Real tables stay far below it: 2,000 x 64 filled
    /// cells is 17 million units, 50,000 x 10 is 14 million, and 10,000 x 100 about 204 million.
    static let maxWork = 250_000_000

    /// `cells`: at most the table cells cmark creates. `work`: at most the iterations of the
    /// empty-cell and row-span loops.
    static func measure(_ source: String) -> (cells: Int, work: Int) {
        var copy = source
        return copy.withUTF8 { measure(bytes: $0) }
    }

    static func measure(bytes: UnsafeBufferPointer<UInt8>) -> (cells: Int, work: Int) {
        let newline = UInt8(ascii: "\n"), carriageReturn = UInt8(ascii: "\r")
        let pipe = UInt8(ascii: "|"), dash = UInt8(ascii: "-"), colon = UInt8(ascii: ":")
        let caret = UInt8(ascii: "^"), space = UInt8(ascii: " "), tab = UInt8(ascii: "\t")
        let verticalTab: UInt8 = 0x0B, formFeed: UInt8 = 0x0C

        var cells = 0
        var work = 0
        // State of the current run of non-blank lines.
        var widest = 0              // widest delimiter candidate so far; 0 if none
        var pendingWork = 0         // empty-cell work of lines before the first candidate
        var markerLinesAbove = 0    // consecutive lines just above that hold a marker

        func add(_ total: inout Int, _ amount: Int) {
            let (sum, overflow) = total.addingReportingOverflow(amount)
            total = overflow ? .max : sum
        }
        func product(_ values: Int...) -> Int {
            var result = 1
            for value in values {
                let (next, overflow) = result.multipliedReportingOverflow(by: value)
                if overflow { return .max }
                result = next
            }
            return result
        }

        var start = 0
        let count = bytes.count
        while start < count || (start == count && count == 0) {
            // Find the end of the line.
            var end = start
            while end < count, bytes[end] != newline, bytes[end] != carriageReturn { end += 1 }
            var next = end
            if next < count {
                next += (bytes[next] == carriageReturn && next + 1 < count && bytes[next + 1] == newline) ? 2 : 1
            }

            var pipes = 0
            var blank = true
            var markers = 0
            var index = start
            while index < end {
                let byte = bytes[index]
                if byte == pipe { pipes += 1 }
                if byte != space && byte != tab { blank = false }
                if byte == caret {
                    var after = index + 1
                    while after < end, bytes[after] == space || bytes[after] == tab
                            || bytes[after] == verticalTab || bytes[after] == formFeed {
                        after += 1
                    }
                    if after == end || bytes[after] == pipe { markers += 1 }
                }
                index += 1
            }

            if blank {
                widest = 0
                pendingWork = 0
                markerLinesAbove = 0
            } else {
                // Delimiter candidate: the trailing run of delimiter characters holds a dash.
                var runPipes = 0
                var runHasDash = false
                var back = end
                while back > start {
                    let byte = bytes[back - 1]
                    guard byte == pipe || byte == dash || byte == colon || byte == space
                        || byte == tab || byte == verticalTab || byte == formFeed else { break }
                    if byte == pipe { runPipes += 1 }
                    if byte == dash { runHasDash = true }
                    back -= 1
                }
                let columns = runHasDash ? runPipes + 1 : 0

                if widest > 0 {
                    add(&cells, widest)
                    add(&work, product(markers, widest + 1, markerLinesAbove + 1))
                }
                if columns > 0 {
                    add(&cells, columns)
                }
                let emptyCellWork = product(2, pipes + 1, pipes + 1)
                if widest > 0 || columns > 0 {
                    add(&work, pendingWork)
                    pendingWork = 0
                    add(&work, emptyCellWork)
                } else {
                    add(&pendingWork, emptyCellWork)
                }
                widest = max(widest, columns)
                markerLinesAbove = markers > 0 ? markerLinesAbove + 1 : 0
            }

            if next >= count { break }
            start = next
        }
        return (cells, work)
    }
}

// MARK: - Worker gate

/// A counting gate with FIFO hand-off, shared by blocking callers and async jobs.
///
/// A released slot goes straight to the oldest waiter: a blocked thread is woken, and an
/// async job is started right there, on the releasing thread, so a slot never waits for a
/// task to be scheduled. An async job cancelled before it gets a slot is removed and told
/// so. Every waiter is stored in exactly one place and removed under the lock before it is
/// started, cancelled or woken, so each of those happens exactly once.
final class WorkerGate: Sendable {
    typealias Action = @Sendable () -> Void

    private enum Waiter: Sendable {
        /// Registered, not yet submitted.
        case pending
        /// Cancelled before it was submitted.
        case cancelled
        case job(start: Action, cancel: Action)
        case blocked(DispatchSemaphore)
    }

    private struct State: Sendable {
        var available: Int
        var nextTicket: UInt64 = 0
        var waiters: [UInt64: Waiter] = [:]
        /// Tickets of queued jobs and blocked threads, oldest first.
        var queue: [UInt64] = []

        mutating func makeTicket() -> UInt64 {
            nextTicket += 1
            return nextTicket
        }

        mutating func takeSlotIfFree() -> Bool {
            guard available > 0, queue.isEmpty else { return false }
            available -= 1
            return true
        }
    }

    private enum Wake: Sendable {
        case start(UInt64, Action)
        case cancel(UInt64, Action)
        case signal(DispatchSemaphore)
    }

    private let state: OSAllocatedUnfairLock<State>
    /// Called once per async job as it is started (`true`) or cancelled (`false`); tests only.
    private let onWake: (@Sendable (_ ticket: UInt64, _ started: Bool) -> Void)?

    init(slots: Int, onWake: (@Sendable (_ ticket: UInt64, _ started: Bool) -> Void)? = nil) {
        precondition(slots > 0)
        state = OSAllocatedUnfairLock(initialState: State(available: slots))
        self.onWake = onWake
    }

    /// Free slots and queued waiters (test instrumentation).
    var snapshot: (available: Int, queued: Int) {
        state.withLock { ($0.available, $0.queue.count) }
    }

    /// Waits, blocking the thread, until a slot is free. Pair with `release()`.
    func acquireBlocking() {
        let semaphore = state.withLock { state -> DispatchSemaphore? in
            if state.takeSlotIfFree() { return nil }
            let semaphore = DispatchSemaphore(value: 0)
            let ticket = state.makeTicket()
            state.waiters[ticket] = .blocked(semaphore)
            state.queue.append(ticket)
            return semaphore
        }
        semaphore?.wait()
    }

    /// Reserves a ticket for an async job, so a cancellation that arrives before `submit`
    /// is not lost.
    func register() -> UInt64 {
        state.withLock { state in
            let ticket = state.makeTicket()
            state.waiters[ticket] = .pending
            return ticket
        }
    }

    /// Runs `start` once the job holds a slot (now, or later on a releasing thread), or
    /// `cancel` if the job was cancelled first. `start` must lead to exactly one `release()`.
    func submit(_ ticket: UInt64, start: @escaping Action, cancel: @escaping Action) {
        let wake = state.withLock { state -> Wake? in
            switch state.waiters[ticket] {
            case .cancelled:
                state.waiters[ticket] = nil
                return .cancel(ticket, cancel)
            case .pending:
                if state.takeSlotIfFree() {
                    state.waiters[ticket] = nil
                    return .start(ticket, start)
                }
                state.waiters[ticket] = .job(start: start, cancel: cancel)
                state.queue.append(ticket)
                return nil
            default:
                preconditionFailure("Gate ticket \(ticket) submitted twice")
            }
        }
        perform(wake)
    }

    /// Removes a job that doesn't hold a slot yet. A started job is left alone.
    func cancel(_ ticket: UInt64) {
        let wake = state.withLock { state -> Wake? in
            switch state.waiters[ticket] {
            case .pending:
                state.waiters[ticket] = .cancelled
                return nil
            case .job(_, let cancel):
                state.waiters[ticket] = nil
                state.queue.removeAll { $0 == ticket }
                return .cancel(ticket, cancel)
            default:
                return nil
            }
        }
        perform(wake)
    }

    func release() {
        let wake = state.withLock { state -> Wake? in
            while !state.queue.isEmpty {
                let ticket = state.queue.removeFirst()
                switch state.waiters.removeValue(forKey: ticket) {
                case .job(let start, _):
                    return .start(ticket, start)
                case .blocked(let semaphore):
                    return .signal(semaphore)
                default:
                    preconditionFailure("Gate queue holds ticket \(ticket) that isn't waiting")
                }
            }
            state.available += 1
            return nil
        }
        perform(wake)
    }

    private func perform(_ wake: Wake?) {
        switch wake {
        case .start(let ticket, let start):
            onWake?(ticket, true)
            start()
        case .cancel(let ticket, let cancel):
            onWake?(ticket, false)
            cancel()
        case .signal(let semaphore):
            semaphore.signal()
        case nil:
            break
        }
    }
}
