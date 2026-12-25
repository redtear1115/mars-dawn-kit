#if os(macOS)
import AppKit
import Foundation
import PDFKit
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
}
#endif
