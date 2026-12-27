#if os(macOS)
import AppKit
import Foundation
import Testing
@testable import MarsDawnExport
@testable import MarsDawnKit

/// `DocumentExporter.diagramErrorDetails` reports two different document lines for a failed
/// Mermaid diagram (mars-dawn-kit#114) — not a fallback pair, each has its own condition for
/// being present:
/// - `fenceLine`: the document line the diagram's fence (` ```mermaid `) starts on, present
///   whenever the block's own `data-line` is known.
/// - `line`: the document line **of the error itself** — `fenceLine` plus the line of the
///   diagram's source the error points at (`preview.js`'s `mermaidSourceLine`) — present only
///   when Mermaid's message names a line (some errors, like an undetected diagram type, don't),
///   it traces back to one source line, *and* `fenceLine` is known.
///
/// Additive, not a replacement: `diagramErrors` (`[String]`) and `runReportingDiagrams`'s 2-tuple
/// are both unchanged, since they're public API (the app's own `ReviewPrompterTests.swift`
/// returns `runReportingDiagrams(...)` directly as `-> (completed: Bool, diagramErrors:
/// [String])`) and part of a published, `additionalProperties: false` JSON schema (marsdawn-mcp,
/// mars-dawn-website) that existing readers may already validate against.
/// `diagramErrorDetails`/`runReportingDiagramDetails` carry the same failures, in the same order,
/// each with its two lines.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct DiagramErrorLineTests {
    /// A diagram whose error names a line: both `fenceLine` (the fence's own line) and `line`
    /// (the error's line, `fenceLine` + Mermaid's own line number) are present and distinct.
    @Test func fenceLineAndLineAreBothPresentAndDistinctWhenTheFenceHasOneAndTheErrorNamesALine() async throws {
        let markdown = """
        # Title

        Para one.

        ```mermaid
        flowchart LR
          this is not valid (((
        ```

        Para two.
        """
        let fenceLine = try #require(markdown.components(separatedBy: "\n").firstIndex(of: "```mermaid")) + 1

        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: markdown, theme: .dawn)

        // Unchanged shape: still one plain message per failed diagram.
        #expect(exporter.diagramErrors.count == 1)
        #expect(!exporter.diagramErrors[0].isEmpty)

        #expect(exporter.diagramErrorDetails.count == 1)
        let detail = try #require(exporter.diagramErrorDetails.first)
        #expect(detail.fenceLine == fenceLine, "diagramErrorDetails: \(exporter.diagramErrorDetails)")
        // The invalid syntax is the diagram's second line ("line 2" in Mermaid's own message,
        // right after the `flowchart` type line), so the error's own document line is the
        // fence's own line plus two — a different number from fenceLine itself.
        #expect(detail.line == fenceLine + 2, "diagramErrorDetails: \(exporter.diagramErrorDetails)")
        #expect(detail.message == exporter.diagramErrors[0])
    }

    /// A diagram whose error names no line at all (an undetected diagram type): `fenceLine` is
    /// still present — it comes from the block's own `data-line`, not from the message — but
    /// `line` is absent, since there's no Mermaid line number to map.
    @Test func fenceLineIsPresentButLineIsAbsentWhenTheErrorNamesNoLine() async throws {
        let markdown = """
        # Title

        ```mermaid
        this is not a recognised diagram type at all
        ```
        """
        let fenceLine = try #require(markdown.components(separatedBy: "\n").firstIndex(of: "```mermaid")) + 1

        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: markdown, theme: .dawn)

        #expect(exporter.diagramErrors.count == 1, "diagramErrors: \(exporter.diagramErrors)")
        let detail = try #require(exporter.diagramErrorDetails.first)
        // Positive control: the message really doesn't name a line — if it did, this fixture
        // wouldn't be testing what its name says.
        #expect(!detail.message.lowercased().contains("line"), "fixture no longer names no line: \(detail.message)")
        #expect(detail.fenceLine == fenceLine, "diagramErrorDetails: \(exporter.diagramErrorDetails)")
        #expect(detail.line == nil, "diagramErrorDetails: \(exporter.diagramErrorDetails)")
    }

    /// A mermaid fence inside a footnote's own text never gets a `data-line` (#44 — footnote
    /// text is rendered with no line attributes at all), so neither `fenceLine` nor `line` (which
    /// needs `fenceLine`) can be known.
    @Test func bothAreAbsentWhenTheFenceHasNoDataLine() async throws {
        let markdown = """
        Text.[^a]

        [^a]: A note.

            ```mermaid
            this is not valid (((
            ```
        """

        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: markdown, theme: .dawn)

        #expect(exporter.diagramErrors.count == 1, "diagramErrors: \(exporter.diagramErrors)")
        #expect(exporter.diagramErrorDetails.count == 1, "diagramErrorDetails: \(exporter.diagramErrorDetails)")
        let detail = try #require(exporter.diagramErrorDetails.first)
        #expect(detail.fenceLine == nil, "diagramErrorDetails: \(exporter.diagramErrorDetails)")
        #expect(detail.line == nil, "diagramErrorDetails: \(exporter.diagramErrorDetails)")
        #expect(!detail.message.isEmpty)
    }

    /// The CLI's export path (`DocumentExporter.exportPDF`, via `runReportingDiagramDetails`)
    /// carries both the unchanged `diagramErrors` and the additive `diagramErrorDetails` through,
    /// in the same order, with both lines intact.
    @Test func exportPDFCarriesBothLinesThrough() async throws {
        let markdown = """
        # Title

        ```mermaid
        flowchart LR
          this is not valid (((
        ```
        """
        let fenceLine = try #require(markdown.components(separatedBy: "\n").firstIndex(of: "```mermaid")) + 1
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("export.pdf")

        let result = try await DocumentExporter.exportPDF(
            markdown: markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false
        )
        #expect(result.diagramErrors.count == 1)
        #expect(result.diagramErrorDetails.count == 1)
        #expect(result.diagramErrorDetails.first?.fenceLine == fenceLine)
        #expect(result.diagramErrorDetails.first?.line == fenceLine + 2)
        #expect(result.diagramErrorDetails.first?.message == result.diagramErrors.first)
    }

    /// `runReportingDiagrams` itself — the exact function the app's `ReviewPrompterTests.swift`
    /// returns directly as `-> (completed: Bool, diagramErrors: [String])` — still returns
    /// exactly that 2-tuple shape (this call wouldn't type-check otherwise), unaffected by the
    /// new details.
    @Test func runReportingDiagramsIsStillTheOriginalTwoTupleShape() async throws {
        let markdown = "```mermaid\nflowchart LR\n  this is not valid (((\n```\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        let result: (completed: Bool, diagramErrors: [String]) = try await DocumentExporter.runReportingDiagrams(
            markdown: markdown, theme: .dawn, baseDirectory: nil, allowRemoteImages: false,
            printInfo: NSPrintInfo.shared, window: nil
        ) { info, operation in
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
            operation.showsPrintPanel = false
            operation.showsProgressPanel = false
        }
        #expect(result.completed)
        #expect(!result.diagramErrors.isEmpty)
    }

    /// One diagram with one mistake, and the document line the mistake is on. `marker` is the text
    /// of that line, so the expectation is read off the document rather than counted by hand.
    struct LineCase: Sendable, CustomTestStringConvertible {
        let name: String
        let diagram: String
        var testDescription: String { name }
    }

    /// In every diagram `@` marks the offending line (it's removed before rendering). Mermaid
    /// strips some of each diagram before parsing it, so its own line numbers fall short of these.
    nonisolated private static let lineCases: [LineCase] = [
        // Nothing stripped: must not shift.
        .init(name: "plain flowchart", diagram: "flowchart LR\n  A-->B\n@  B-->(\n"),
        .init(name: "front matter", diagram: "---\ntitle: x\n---\nflowchart LR\n  A-->B\n@  B-->(\n"),
        .init(name: "front matter and blank lines", diagram: "---\ntitle: x\n---\n\n\nflowchart LR\n  A-->B\n@  B-->(\n"),
        .init(name: "comment lines", diagram: "%% one\nflowchart LR\n  %% two\n  A-->B\n\n  %% three\n@  B-->(\n"),
        .init(name: "init directive", diagram: "%%{init: {'theme': 'base'}}%%\nflowchart LR\n  A-->B\n@  B-->(\n"),
        .init(name: "multi-line init directive", diagram: "%%{init: {\n  'theme': 'base'\n}}%%\nflowchart LR\n  A-->B\n@  B-->(\n"),
        .init(name: "leading blank lines", diagram: "\n\n\nflowchart LR\n  A-->B\n@  B-->(\n"),
        .init(name: "blank lines after a closing brace", diagram: "flowchart LR\n  A{x}\n\n\n  A-->B\n@  B-->(\n"),
        .init(name: "everything at once", diagram: "---\ntitle: x\n---\n\n%%{init: {'theme': 'base'}}%%\n\n%% note\nflowchart LR\n  A{x}\n\n  A-->B\n@  B-->(\n"),
        // Read to the end of the input: the line that opened what was never closed.
        .init(name: "unclosed [", diagram: "flowchart LR\n  A-->B\n@  B[unclosed\n  C-->D\n  D-->E\n"),
        .init(name: "unclosed |", diagram: "flowchart LR\n  A-->B\n@  B-->|unclosed C\n  C-->D\n  D-->E\n"),
        .init(name: "unclosed (", diagram: "flowchart LR\n  A-->B\n@  B(unclosed\n  C-->D\n  D-->E\n"),
        .init(name: "unclosed {", diagram: "flowchart LR\n  A-->B\n@  B{unclosed\n  C-->D\n  D-->E\n"),
        .init(name: "unclosed \"", diagram: "flowchart LR\n  A-->B\n@  B[\"unclosed]\n  C-->D\n  D-->E\n"),
        .init(name: "unclosed [ after comments", diagram: "%% one\n%% two\nflowchart LR\n  A-->B\n@  B[unclosed\n  C-->D\n"),
        .init(name: "arrow with no target at the end", diagram: "flowchart LR\n  A-->B\n@  B-->\n"),
        .init(name: "subgraph with no end", diagram: "flowchart LR\n  subgraph one\n  A-->B\n@  B-->C\n"),
        .init(name: "subgraph with no end, then comments", diagram: "flowchart LR\n  subgraph one\n  A-->B\n@  B-->C\n%% done\n\n"),
        // Other diagram types.
        .init(name: "class note with an unclosed \"", diagram: "classDiagram\n  class A\n@  note \"open\n  class C\n"),
        .init(name: "state with an unclosed \"", diagram: "stateDiagram-v2\n  a-->b\n@  state \"open\n  c-->d\n"),
        .init(name: "sequence", diagram: "---\ntitle: x\n---\nsequenceDiagram\n  %% note\n  A->>B: x\n@  A->>\n  B->>A: z\n"),
        .init(name: "sequence loop with no end", diagram: "%% note\nsequenceDiagram\n  A->>B: x\n  loop y\n@  B->>A: z\n"),
        .init(name: "pie (Langium)", diagram: "---\ntitle: x\n---\n%% note\npie\n  \"a\" : 1\n@  \"b\" 2\n"),
        .init(name: "sankey drops blank lines", diagram: "sankey-beta\n\n\na,b,1\n\n\n@c,d\n"),
        .init(name: "agentflow keeps comments", diagram: "---\ntitle: x\n---\nagentflow-beta\n  %% one\n  %% two\n  a-->b\n@  b-->(\n"),
    ]

    /// `diagram` without its `@`, fenced, and the document line that `@` was on.
    private static func fenced(_ diagram: String, after prefix: String = "# Title\n\n", indent: String = "") -> (markdown: String, line: Int) {
        let body = diagram.dropLast().components(separatedBy: "\n").map { indent + $0 }.joined(separator: "\n")
        let marked = "\(prefix)\(indent)```mermaid\n\(body)\n\(indent)```\n"
        let line = marked.components(separatedBy: "\n").firstIndex { $0.contains("@") }! + 1
        return (marked.replacingOccurrences(of: "@", with: ""), line)
    }

    private func details(_ markdown: String) async throws -> [DocumentExporter.DiagramError] {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: markdown, theme: .dawn)
        return exporter.diagramErrorDetails
    }

    @Test(arguments: lineCases) func theLineIsTheOneTheMistakeIsOn(_ testCase: LineCase) async throws {
        let (markdown, line) = Self.fenced(testCase.diagram)
        let found = try await details(markdown)
        #expect(found.map(\.line) == [line], "\(found)")
        #expect(found.first?.message.contains("line \(line)") == true, "\(found)")
    }

    /// Where the fence sits, and how the file ends its lines, moves nothing.
    @Test func theLineIsRightWhereverTheFenceIs() async throws {
        let diagram = "%% note\nflowchart LR\n  A-->B\n@  B-->(\n"
        let documents: [(String, (markdown: String, line: Int))] = [
            ("block quote", Self.fenced(diagram, after: "Intro.\n\n", indent: "> ")),
            ("list item", Self.fenced(diagram, after: "- item\n\n", indent: "  ")),
            ("document front matter", Self.fenced(diagram, after: "---\ntitle: doc\n---\n\n# Title\n\n")),
        ]
        for (name, document) in documents {
            let found = try await details(document.markdown)
            #expect(found.map(\.line) == [document.line], "\(name): \(found)")
        }
        let (markdown, line) = Self.fenced("---\ntitle: x\n---\n\n" + diagram)
        let crlf = try await details(markdown.replacingOccurrences(of: "\n", with: "\r\n"))
        #expect(crlf.map(\.line) == [line], "CRLF: \(crlf)")
    }

    @Test func eachDiagramInADocumentGetsItsOwnLine() async throws {
        let first = Self.fenced("%% one\n%% two\nflowchart LR\n@  B-->(\n")
        let second = Self.fenced("flowchart LR\n  A-->B\n@  B-->(\n", after: first.markdown + "\nBetween.\n\n")
        let third = Self.fenced("\n\nflowchart LR\n@  B[open\n  C-->D\n", after: second.markdown + "\n")
        let found = try await details(third.markdown)
        #expect(found.map(\.line) == [first.line, second.line, third.line], "\(found)")
    }

    /// A directive spanning lines that leaves text on both sides joins two source lines into one:
    /// an error there belongs to neither for certain, so no line is given.
    @Test func aLineJoinedFromTwoSourceLinesGivesNoLine() async throws {
        let (markdown, _) = Self.fenced("flowchart LR\n@  A-->B %%{init: {\n}}%% -->(\n")
        let found = try await details(markdown)
        #expect(found.count == 1, "\(found)")
        #expect(found.first?.fenceLine == 3, "\(found)")
        #expect(found.first?.line == nil, "\(found)")
        // Positive control: Mermaid's message does name a line, so nil isn't for lack of one.
        #expect(found.first?.message.contains("line 2") == true, "\(found)")
    }
}
#endif
