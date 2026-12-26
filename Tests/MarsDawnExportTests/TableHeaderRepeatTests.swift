#if os(macOS)
import AppKit
import Foundation
import PDFKit
import WebKit
import Testing
@testable import MarsDawnExport

/// A table that runs over pages starts each of them with its header (mars-dawn-kit#315). Read
/// from the exported PDF, page by page.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(10)))
struct TableHeaderRepeatTests {
    /// `rows` rows labelled `<prefix>01`…, under a header whose first cell is `<prefix>KEY`.
    nonisolated static func table(_ prefix: String, rows: Int) -> String {
        var lines = ["| \(prefix)KEY | Item | Note |", "| --- | --- | --- |"]
        for row in 1...rows {
            lines.append("| \(prefix)\(String(format: "%02d", row)) | Part | A note for this row |")
        }
        return lines.joined(separator: "\n")
    }

    static func pageTexts(_ markdown: String, layout: ExportLayout, paper: DocumentExporter.Paper) async throws -> [String] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("table-headers-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await DocumentExporter.exportPDF(
            markdown: markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false, paper: paper,
            layout: layout, inspect: nil
        )
        let document = try #require(PDFDocument(url: url))
        return (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
    }

    /// Every page with a row of the table also has its header, every page with its header has a
    /// row, each row is printed once, in order, and no page is blank (these documents hold no
    /// images). Returns how many pages the table is on.
    @discardableResult
    static func expectHeaderOnEveryPage(
        _ pages: [String], prefix: String, rows: Int, _ context: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> Int {
        let row = try Regex("\(prefix)([0-9]{2})")
        var printed: [Int] = []
        var tablePages = 0
        for (index, text) in pages.enumerated() {
            #expect(!text.isEmpty, "\(context): page \(index + 1) is blank", sourceLocation: sourceLocation)
            let numbers = text.matches(of: row).compactMap { $0.output[1].substring.flatMap { Int($0) } }
            printed += numbers
            if !numbers.isEmpty { tablePages += 1 }
            #expect(numbers.isEmpty != text.contains("\(prefix)KEY"),
                    "\(context): page \(index + 1) has rows \(numbers) and header \(text.contains("\(prefix)KEY"))",
                    sourceLocation: sourceLocation)
        }
        #expect(printed == Array(1...rows), "\(context): rows printed once, in order: \(printed)", sourceLocation: sourceLocation)
        return tablePages
    }

    @Test(arguments: [ExportLayout.document, .manual, .handout], [DocumentExporter.Paper.a4, .letter])
    func aLongTableRepeatsItsHeader(layout: ExportLayout, paper: DocumentExporter.Paper) async throws {
        // Starts mid-page and spans three pages or more; a second long table follows.
        let markdown = "# Tables\n\nBefore.\n\n" + Self.table("A", rows: 70)
            + "\n\nBetween.\n\n" + Self.table("B", rows: 45) + "\n\nAfter.\n"
        let pages = try await Self.pageTexts(markdown, layout: layout, paper: paper)
        let first = try Self.expectHeaderOnEveryPage(pages, prefix: "A", rows: 70, "\(layout) \(paper)")
        let second = try Self.expectHeaderOnEveryPage(pages, prefix: "B", rows: 45, "\(layout) \(paper)")
        #expect(first >= 3, "precondition: table A runs over pages: \(first)")
        #expect(second >= 2, "precondition: table B runs over pages: \(second)")
    }

    /// Wherever the table starts on its page, the header is never left alone at the foot.
    /// The table is taller than what stays with its heading, and `filler` paragraphs move the
    /// page's end through it row by row. Nor is a page left blank where only the first row fits
    /// under the header and its box runs past the foot (Letter, 18 fillers, on macOS 27).
    @Test(arguments: Array(10...22), [DocumentExporter.Paper.a4, .letter])
    func aHeaderIsNeverLeftAtTheFootOfAPage(filler: Int, paper: DocumentExporter.Paper) async throws {
        let markdown = (0..<filler).map { "Filler \($0)." }.joined(separator: "\n\n")
            + "\n\n## Heading\n\n" + Self.table("C", rows: 12) + "\n"
        let pages = try await Self.pageTexts(markdown, layout: .document, paper: paper)
        try Self.expectHeaderOnEveryPage(pages, prefix: "C", rows: 12, "filler \(filler) \(paper)")
    }

    // MARK: Properties

    /// One table of the property tests: its rows are labelled `<prefix>001`… under `<prefix>KEY`.
    struct Sample {
        var prefix: String
        var rows: Int
        var head: [String]
        var cells: @Sendable (Int) -> [String]

        func label(_ row: Int) -> String { prefix + String(format: "%03d", row) }

        var markdown: String {
            var lines = ["| " + ([prefix + "KEY"] + head).joined(separator: " | ") + " |",
                         "|" + String(repeating: " --- |", count: head.count + 1)]
            for row in 1...rows {
                lines.append("| " + ([label(row)] + cells(row)).joined(separator: " | ") + " |")
            }
            return lines.joined(separator: "\n")
        }
    }

    /// Documents whose rows print taller or wider than they look on screen, or that are long.
    enum Shape: String, CaseIterable, CustomTestStringConvertible {
        /// Links, whose address the handbook and handout print after them.
        case links
        /// Long rows of one height, over several pages.
        case plain
        /// Code cells wider than the page: WebKit shrinks the whole document.
        case wide
        /// Rows that wrap over one to four lines.
        case wrapping

        var testDescription: String { rawValue }

        var sample: Sample {
            switch self {
            case .links:
                Sample(prefix: "R", rows: 50, head: ["Reference"]) { row in
                    ["[Spec](https://example.com/docs/specification/section-\(row)/long-anchor-name)"]
                }
            case .plain:
                Sample(prefix: "R", rows: 120, head: ["Item", "Note"]) { _ in ["Part", "A note for this row"] }
            case .wide:
                Sample(prefix: "R", rows: 90, head: (1...5).map { "Column \($0)" }) { _ in
                    (1...5).map { "`max_retry_count_\($0)`" }
                }
            case .wrapping:
                Sample(prefix: "R", rows: 60, head: ["Item", "Note"]) { row in
                    ["Part", String(repeating: "a longer note that wraps ", count: 1 + (row * 7) % 9)]
                }
            }
        }
    }

    struct Line {
        var row: Int
        var bottom: CGFloat
    }

    /// Exports `markdown`; returns the PDF and how many probe prints the split took.
    static func export(
        _ markdown: String, layout: ExportLayout, paper: DocumentExporter.Paper
    ) async throws -> (document: PDFDocument, probes: Int) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("table-headers-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var probes = 0
        var hooks = ManualHooks()
        hooks.tableProbes = { probes = $0 }
        _ = try await DocumentExporter.exportPDF(
            markdown: markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false, paper: paper,
            layout: layout, inspect: nil, hooks: hooks
        )
        let data = try Data(contentsOf: url)
        return (try #require(PDFDocument(data: data)), probes)
    }

    /// What must hold wherever the pages of the platform end:
    /// - every page from a table's first to its last has rows of it and its header;
    /// - each row is printed once, in order;
    /// - every page a table goes on from is filled, up to a couple of rows, to its foot.
    static func expectFilledPages(
        _ document: PDFDocument, _ sample: Sample, layout: ExportLayout, paper: DocumentExporter.Paper, _ context: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let pattern = try NSRegularExpression(pattern: sample.prefix + "([0-9]{3})")
        var pages: [(index: Int, lines: [Line], header: Bool)] = []
        for index in 0..<document.pageCount {
            let page = try #require(document.page(at: index))
            let text = page.string ?? ""
            let lines = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> Line? in
                guard let range = Range(match.range(at: 1), in: text), let row = Int(text[range]),
                      let selection = page.selection(for: match.range) else { return nil }
                return Line(row: row, bottom: selection.bounds(for: page).minY)
            }
            let header = text.contains(sample.prefix + "KEY")
            #expect(lines.isEmpty != header, "\(context): page \(index + 1) has \(lines.count) rows and header \(header)",
                    sourceLocation: sourceLocation)
            if !lines.isEmpty { pages.append((index, lines, header)) }
        }
        #expect(pages.flatMap { $0.lines.map(\.row) } == Array(1...sample.rows), "\(context): rows once, in order",
                sourceLocation: sourceLocation)
        let first = try #require(pages.first).index
        #expect(pages.map(\.index) == Array(first..<(first + pages.count)), "\(context): no page without rows inside the table",
                sourceLocation: sourceLocation)
        let margins = layout.pageMargins
        let height = paper.size.height - margins.top - margins.bottom
        let pitch = pages.flatMap { page in zip(page.lines, page.lines.dropFirst()).map { $0.bottom - $1.bottom } }.max() ?? 0
        for page in pages.dropLast() {
            let gap = (page.lines.last?.bottom ?? 0) - margins.bottom
            #expect(gap <= max(2.2 * pitch, 0.1 * height),
                    "\(context): page \(page.index + 1) leaves \(Int(gap)) pt of \(Int(height)) after \(page.lines.count) rows",
                    sourceLocation: sourceLocation)
        }
    }

    /// A table that goes over several pages isn't pushed off the page its text before ends on:
    /// when it starts at the top of a page, the page before is filled well down.
    static func expectStartedUnderWhatIsBefore(
        _ document: PDFDocument, _ sample: Sample, layout: ExportLayout, paper: DocumentExporter.Paper, _ context: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let texts = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
        let pages = texts.indices.filter { texts[$0].contains(sample.prefix + "KEY") }
        guard pages.count > 1, let first = pages.first, first > 0, texts[first].hasPrefix(sample.prefix + "KEY"),
              let page = document.page(at: first - 1) else { return }
        let margins = layout.pageMargins
        // Lines of the body only: a footer sits in the bottom margin.
        let lowest = page.selection(for: page.bounds(for: .mediaBox))?.selectionsByLine()
            .map { $0.bounds(for: page).minY }.filter { $0 >= margins.bottom - 1 }.min() ?? paper.size.height
        let height = paper.size.height - margins.top - margins.bottom
        #expect(lowest - margins.bottom <= 0.35 * height,
                "\(context): page \(first) is left blank from \(Int(lowest - margins.bottom)) pt above its foot",
                sourceLocation: sourceLocation)
    }

    @Test(arguments: Shape.allCases, [ExportLayout.document, .manual, .handout])
    func everyPageOfATableIsFilledAndHasItsHeader(shape: Shape, layout: ExportLayout) async throws {
        for paper in [DocumentExporter.Paper.a4, .letter] {
            let sample = shape.sample
            let markdown = "# Tables\n\nBefore.\n\n" + sample.markdown + "\n\nAfter the table.\n"
            let (document, _) = try await Self.export(markdown, layout: layout, paper: paper)
            let context = "\(shape) \(layout) \(paper)"
            try Self.expectFilledPages(document, sample, layout: layout, paper: paper, context)
            let last = document.page(at: document.pageCount - 1)?.string ?? ""
            #expect(last.contains("After the table") || last.contains(sample.label(sample.rows)),
                    "\(context): the last page holds the end of the document")
        }
    }

    /// Tables that start partway down a page, after headings, prose or code, whose rows are of
    /// uneven height, and ones of many code columns, which the handout keeps whole.
    @Test(arguments: [ExportLayout.document, .manual, .handout])
    func tablesAmongOtherContentFillTheirPages(layout: ExportLayout) async throws {
        let samples = (1...12).map { number in
            Sample(prefix: "M\(String(format: "%02d", number))x", rows: 8 + (number * 17) % 50, head: ["Item", "Note"]) { row in
                ["Part", String(repeating: "wraps and wraps ", count: 1 + (row * number) % 5)]
            }
        }
        var mixed = "# Tables\n\n"
        for (index, sample) in samples.enumerated() {
            switch index % 4 {
            case 0: mixed += "## Heading \(index)\n\n### Sub \(index)\n\n"
            case 1: mixed += String(repeating: "A long paragraph of ordinary prose that goes on. ", count: 3 + index * 3) + "\n\n"
            case 2: mixed += "```\n" + (0..<(5 + index * 2)).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n```\n\n"
            default: mixed += "# Chapter \(index)\n\nShort.\n\n"
            }
            mixed += sample.markdown + "\n\n"
        }
        let wide = [5, 7].map { columns in
            Sample(prefix: "R", rows: 90, head: (1...columns).map { "Column \($0)" }) { _ in
                (1...columns).map { "`max_retry_count_\($0)`" }
            }
        }
        let documents = [(mixed, samples)] + wide.map { ("# T\n\n" + $0.markdown + "\n", [$0]) }
        for paper in [DocumentExporter.Paper.a4, .letter] {
            for (number, entry) in documents.enumerated() {
                let (document, _) = try await Self.export(entry.0, layout: layout, paper: paper)
                for sample in entry.1 {
                    let context = "document \(number) \(sample.prefix) \(layout) \(paper)"
                    try Self.expectFilledPages(document, sample, layout: layout, paper: paper, context)
                    Self.expectStartedUnderWhatIsBefore(document, sample, layout: layout, paper: paper, context)
                }
            }
        }
    }

    /// Every long table of many gets its headers, without a print for each page of them.
    @Test(arguments: [ExportLayout.document, .manual, .handout])
    func manyLongTablesAllRepeatTheirHeaders(layout: ExportLayout) async throws {
        let samples = (1...20).map { number in
            Sample(prefix: "T\(String(format: "%02d", number))x", rows: 45, head: ["Item", "Note"]) { _ in ["Part", "A note for this row"] }
        }
        let markdown = "# Tables\n\n" + samples.enumerated().map { "Intro \($0.offset).\n\n" + $0.element.markdown }
            .joined(separator: "\n\n") + "\n"
        let (document, probes) = try await Self.export(markdown, layout: layout, paper: .a4)
        for sample in samples {
            try Self.expectFilledPages(document, sample, layout: layout, paper: .a4, "\(sample.prefix) \(layout)")
        }
        // A bound on the export's time that doesn't depend on the machine: each probe prints the
        // whole document once, and they must not grow with the number of tables.
        #expect((2...8).contains(probes), "\(layout): \(probes) probe prints for \(samples.count) tables")
    }

    // MARK: Probe and print, and tables far apart (PR #330 review)

    /// Some words, how many and which fixed by `seed`.
    nonisolated static func words(_ seed: Int, _ count: Int) -> String {
        let all = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron".split(separator: " ")
        return (0..<count).map { String(all[(seed * 7 + $0 * 11 + $0 * $0) % all.count]) }.joined(separator: " ")
    }

    /// The last probe is split as the print is, so both must break their pages at the same
    /// rows: an invisible marker that takes room lays the probe out unlike the print. The
    /// last column's text wraps over the whole width, so a marker sticking out to its right
    /// widens the page; how far depends on the token's letters.
    @Test(arguments: ["tmmepxbcudnvbtgb", "twwwwwwwwwwwwwww", "tiiiiiiiiiiiiiii"],
          [ExportLayout.document, .manual, .handout])
    func theProbeBreaksWhereThePrintDoes(token: String, layout: ExportLayout) async throws {
        let sample = Sample(prefix: "Q", rows: 120, head: ["Note"]) { row in [Self.words(row, 8 + (row * 13) % 60)] }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("table-headers-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var probe: [[String]] = []
        var hooks = ManualHooks()
        hooks.tableToken = token
        hooks.tableProbed = { probe = Self.rowsByPage($0) }
        _ = try await DocumentExporter.exportPDF(
            markdown: sample.markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false, paper: .a4,
            layout: layout, inspect: nil, hooks: hooks
        )
        let printed = Self.rowsByPage(try #require(PDFDocument(url: url)))
        #expect(!probe.isEmpty, "precondition: the probe was read")
        // The handbook's contents pages are not in a probe.
        #expect(probe.filter { !$0.isEmpty } == printed.filter { !$0.isEmpty }, "\(token) \(layout)")
        #expect(layout == .manual || probe.count == printed.count, "\(token) \(layout): \(probe.count) and \(printed.count) pages")
    }

    /// A marker that sticks out of the page to the right widens what is laid out, so the probe
    /// breaks in other places than the print does. A table that reaches the page's edge, with no
    /// padding to hide in, shows it.
    @Test func markingTheRowsDoesNotWidenThePage() async throws {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        _ = try await webView.callAsyncJavaScript(
            """
            document.documentElement.innerHTML = '<body style="margin:0"><div id="content">'
              + '<table style="width:100%; border-collapse:collapse"><thead><tr><th style="padding:0">h</th></tr></thead>'
              + '<tbody><tr><td style="padding:0; text-align:right">a</td></tr></tbody></table></div></body>';
            """,
            contentWorld: .page
        )
        let width = "return document.documentElement.scrollWidth;"
        let before = try await webView.callAsyncJavaScript(width, contentWorld: .page) as? Int
        let marked = try await webView.callAsyncJavaScript(
            TableHeaderRepeat.markScript, arguments: ["token": "twwwwwwwwwwwwwwww"], contentWorld: .page
        ) as? Int
        #expect(marked == 1, "precondition: the table was marked")
        let after = try await webView.callAsyncJavaScript(width, contentWorld: .page) as? Int
        #expect(before == after, "\(before ?? -1) px wide before marking, \(after ?? -1) after")
    }

    /// A theme keeps tables whole; a split one must not be, or WebKit moves a fragment that
    /// runs a little over to a new page and the probe no longer sees where it was planned.
    @Test func aSplitTableIsNotKeptWhole() async throws {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let kept = try await webView.callAsyncJavaScript(
            """
            document.documentElement.innerHTML = '<head><style>table { break-inside: avoid; }</style></head>'
              + '<body><div id="content"><table><thead><tr><th>h</th></tr></thead>'
              + '<tbody><tr><td>a</td></tr><tr><td>b</td></tr></tbody></table></div></body>';
            return getComputedStyle(document.querySelector("table")).breakInside;
            """,
            contentWorld: .page
        ) as? String
        #expect(kept == "avoid", "precondition: the page keeps tables whole")
        _ = try await webView.callAsyncJavaScript(TableHeaderRepeat.markScript, arguments: ["token": "t1"], contentWorld: .page)
        _ = try await webView.callAsyncJavaScript(
            "globalThis.marsDawnTables.tables[0].widths = [100];\n" + TableHeaderRepeat.applyScript,
            arguments: ["token": "t1", "plans": [["newPage": false, "cuts": [1]] as [String: Any]]], contentWorld: .page
        )
        let fragments = try await webView.callAsyncJavaScript(
            "return [...document.querySelectorAll('table')].map((t) => getComputedStyle(t).breakInside);",
            contentWorld: .page
        ) as? [String]
        #expect(fragments == ["auto", "auto"], "\(fragments ?? [])")
    }

    /// Text between two tables that the page gives no box.
    enum Boxless: String, CaseIterable, CustomTestStringConvertible {
        /// Inline math, whose MathML source KaTeX hides.
        case math
        case displayNone
        /// A collapsed block's content, with `details` as written.
        case closedDetails

        var testDescription: String { rawValue }

        var markdown: String {
            switch self {
            case .math: "Energy is $E=mc^2$ here."
            case .displayNone: "Shown <span style=\"display:none\">hidden words</span> text."
            case .closedDetails: "<details>\n<summary>Summary</summary>\n\nFolded words.\n\n</details>"
            }
        }
    }

    @Test(arguments: Boxless.allCases)
    func textWithoutABoxBetweenTablesDoesNotFailTheExport(between: Boxless) async throws {
        let markdown = Self.table("A", rows: 1) + "\n\n" + between.markdown + "\n\n" + Self.table("B", rows: 1) + "\n"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("table-headers-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await DocumentExporter.exportPDF(
            markdown: markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false,
            details: .asWritten
        )
        let document = try #require(PDFDocument(url: url))
        let text = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }.joined(separator: "\n")
        for part in ["AKEY", "A01", "BKEY", "B01"] {
            #expect(text.contains(part), "\(between): \(part) is in the PDF")
        }
    }

    static func rowsByPage(_ document: PDFDocument) -> [[String]] {
        (0..<document.pageCount).map { index in
            (document.page(at: index)?.string ?? "").matches(of: #/Q[0-9]{3}/#).map { String($0.output) }
        }
    }

    /// What is between two tables, when it is more than a page.
    enum Between: String, CaseIterable, CustomTestStringConvertible {
        /// One-line paragraphs, as in the review's document.
        case lines
        /// Paragraphs of several lines, which go to a new page by the theme's orphans and widows.
        case paragraphs

        var testDescription: String { rawValue }

        func text(table: Int) -> String {
            switch self {
            case .lines:
                (1...(45 + table % 3 * 12)).map { "Filler paragraph \($0)." }.joined(separator: "\n\n")
            case .paragraphs:
                (1...(12 + table % 5 * 4)).map { TableHeaderRepeatTests.words($0 + table, 30 + ($0 * 37 + table * 11) % 110) + "." }
                    .joined(separator: "\n\n")
            }
        }
    }

    /// Tables more than a page apart are placed without a probe for each, and no page of the
    /// document, with a table on it or not, is left blank or nearly so.
    @Test(arguments: Between.allCases, [DocumentExporter.Paper.a4, .letter])
    func tablesFarApartTakeFewProbes(between: Between, paper: DocumentExporter.Paper) async throws {
        let samples = (1...20).map { number in
            Sample(prefix: "F\(String(format: "%02d", number))x", rows: 30 + (number * 7) % 25, head: ["Note"]) { _ in ["plain"] }
        }
        let markdown = samples.enumerated().map { between.text(table: $0.offset) + "\n\n" + $0.element.markdown }
            .joined(separator: "\n\n") + "\n"
        let (document, probes) = try await Self.export(markdown, layout: .document, paper: paper)
        for sample in samples {
            try Self.expectFilledPages(document, sample, layout: .document, paper: paper, "\(sample.prefix) \(between) \(paper)")
        }
        let margins = ExportLayout.document.pageMargins
        let height = paper.size.height - margins.top - margins.bottom
        for index in 0..<(document.pageCount - 1) {
            let page = try #require(document.page(at: index))
            let lowest = page.selection(for: page.bounds(for: .mediaBox))?.selectionsByLine()
                .map { $0.bounds(for: page).minY }.min() ?? paper.size.height
            #expect(lowest - margins.bottom <= 0.25 * height,
                    "\(between) \(paper): page \(index + 1) is blank from \(Int(lowest - margins.bottom)) pt above its foot")
        }
        // A table whose start the DOM measurement misses costs a probe of its own; with paragraphs
        // on A4 a few of these twenty do. A probe for every table would be twenty and more.
        #expect((2...12).contains(probes), "\(between) \(paper): \(probes) probe prints for \(samples.count) tables")
    }
}
#endif
