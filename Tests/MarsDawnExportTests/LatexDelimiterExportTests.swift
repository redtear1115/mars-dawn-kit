#if os(macOS)
import Foundation
import PDFKit
import Testing
@testable import MarsDawnExport

@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct LatexDelimiterExportTests {
    @Test func pdfContainsTypesetInlineAndDisplayMath() async throws {
        let markdown = #"""
        Inline \(E=mc^2\) here.

        \[
        \int_0^1 x\,dx
        \]
        """#
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("marsdawn-latex-delimiters-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }

        let result = try await DocumentExporter.exportPDF(
            markdown: markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false
        )
        #expect(result.pageCount >= 1)
        #expect(result.diagramErrors.isEmpty)

        let document = try #require(PDFDocument(url: url))
        let text = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined()
        #expect(text.contains("mc2"))
        #expect(text.filter { $0 == "∫" }.count == 1)
        #expect(!text.contains(#"\("#))
        #expect(!text.contains(#"\["#))
        #expect(!text.contains(#"\int"#))
    }
}
#endif
