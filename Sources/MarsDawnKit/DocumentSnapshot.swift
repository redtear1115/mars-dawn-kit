/// Preview, statistics, outline and math for one version of a Markdown document.
///
/// The results share guarded parses of identical sources. Only values leave the parsing
/// worker, so a snapshot can be kept or passed between tasks.
public struct DocumentSnapshot: Sendable {
    public let renderResult: MarkdownRenderer.RenderResult
    public let statistics: TextStatistics
    public let outline: DocumentOutline
    public let math: MathExtractor.Extraction

    let parseCounts: ParseSession.Counts

    /// Builds a snapshot on a parsing worker and blocks until it finishes.
    public init(markdown: String, options: MarkdownRenderer.Options = .init()) {
        self = MarkdownParsing.onWorker { Self(markdown, options: options) }
    }

    /// Builds a snapshot without blocking the caller. Returns nil if cancelled before starting.
    public static func make(markdown: String, options: MarkdownRenderer.Options = .init()) async -> DocumentSnapshot? {
        await MarkdownParsing.onWorker { Self(markdown, options: options) }
    }

    private init(_ markdown: String, options: MarkdownRenderer.Options) {
        ((renderResult, statistics, outline, math), parseCounts) = ParseSession.withSession {
            let (frontMatter, body, offset) = FrontMatter.split(markdown)
            let markdownBody = frontMatter == nil ? markdown : String(body)
            return (
                MarkdownRenderer.renderResult(markdown, options: options),
                TextStatistics(markdownBody: markdownBody),
                DocumentOutline(markdownBody: markdownBody, lineOffset: offset),
                MathExtractor.extract(from: markdownBody)
            )
        }
    }
}
