#if os(macOS)
import AppKit
import CoreText
import Foundation
import PDFKit
import Testing
@testable import MarsDawnExport
@testable import MarsDawnKit

/// CJK text in an exported PDF reads and searches as the ideographs the page shows, not as the
/// CJK radicals that share their glyphs (mars-dawn-kit#18).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct ToUnicodeRepairTests {
    /// Characters whose glyph PingFang and Songti share with a radical (頁面目文示言一車馬), one
    /// that has its own glyph (食), and ones with no radical twin (中國字).
    static let fixture = "# 頁面目錄\n\n文字顯示：頁面 目 文 示 言 食 一 車 馬 中 國\n"
    static let radicalRanges: [ClosedRange<UInt32>] = [0x2E80...0x2EFF, 0x2F00...0x2FDF]

    private static func radicals(in text: String) -> [Unicode.Scalar] {
        text.unicodeScalars.filter { scalar in radicalRanges.contains { $0.contains(scalar.value) } }
    }

    /// Whether PDFKit's text layer on this OS shows what the ToUnicode CMap says, measured on an
    /// unrepaired glyph run whose CMap maps 頁's glyph to the radical ⾴. macOS 26 does; macOS 15's
    /// PDFKit reads the ideograph there even though the CMap says ⾴ (CI, run 35442187245), so a
    /// text-layer assertion there can't see the bug or the repair. The CMap-level checks below
    /// don't depend on it and run everywhere.
    static let textLayerReadsTheCMap: Bool = {
        let text = PDFDocument(data: glyphRunPDF([("PingFangTC-Regular", "頁")]))?.page(at: 0)?.string ?? ""
        return !radicals(in: text).isEmpty
    }()

    /// Radical destinations left in the CMaps a reader would use (the newest revision of each
    /// ToUnicode object), counted by the repair's own rewrite. `keeping` leaves those out.
    static func radicalDestinations(in pdf: Data, keeping keep: Set<UInt32> = []) throws -> Int {
        let bytes = [UInt8](pdf)
        let start = try #require(ToUnicodeRepair.lastStartXref(bytes))
        var tables = [try #require(ToUnicodeRepair.XrefTable(bytes, at: start))]
        if let prev = tables[0].trailer.range(of: #"/Prev\s+\d+"#, options: .regularExpression)
            .flatMap({ Int(tables[0].trailer[$0].split(separator: " ").last ?? "") }) {
            tables.append(try #require(ToUnicodeRepair.XrefTable(bytes, at: prev)))
        }
        let references = ToUnicodeRepair.toUnicodeReferences(bytes)
        #expect(!references.isEmpty, "precondition: the PDF has ToUnicode CMaps")
        var count = 0
        for (number, generation) in references {
            let table = try #require(tables.first { $0.entries[number]?.generation == generation })
            let entry = try #require(table.entries[number])
            let cmap = try #require(ToUnicodeRepair.streamContents(bytes, object: number, at: entry.offset, table: table))
            count += try #require(ToUnicodeRepair.rewriteCMap(cmap, keeping: keep)).1
        }
        return count
    }

    private func export(_ markdown: String, theme: PreviewTheme, paper: DocumentExporter.Paper = .a4) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tounicode-\(UUID().uuidString).pdf")
        _ = try await DocumentExporter.exportPDF(
            markdown: markdown, to: url, theme: theme, baseDirectory: nil, allowRemoteImages: false, paper: paper
        )
        return url
    }

    // MARK: End to end

    /// In all three font designs (sans, serif, rounded), the text layer holds the ideographs and
    /// search finds them.
    @Test(arguments: [PreviewTheme.dawn, .classic, .vivid])
    func exportedCJKTextReadsAndSearchesAsWritten(theme: PreviewTheme) async throws {
        let url = try await export(Self.fixture, theme: theme)
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try #require(PDFDocument(url: url))
        let text = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined()
        #expect(Self.radicals(in: text).isEmpty, "\(theme): radicals \(Self.radicals(in: text))")
        for word in ["頁面", "目", "文", "示", "言", "一", "車", "馬", "食", "中", "國"] {
            #expect(text.contains(word), "\(theme): \(word) in the text layer")
        }
        for word in ["頁面", "目", "文", "示"] {
            #expect(!document.findString(word, withOptions: []).isEmpty, "\(theme): search finds \(word)")
        }
    }

    /// A radical the document really contains stays a radical: its glyph is the ideograph's
    /// too, so the one mapping can't be right for both, and the source decides. Other radicals
    /// in the same PDF are still repaired.
    @Test func aRadicalInTheSourceStaysARadical() async throws {
        let url = try await export("示 and the radical ⽰, and 頁面.\n", theme: .dawn)
        defer { try? FileManager.default.removeItem(at: url) }
        // In the CMaps, on every OS: ⽰ is the one radical destination left.
        let data = try Data(contentsOf: url)
        #expect(try Self.radicalDestinations(in: data) > 0, "⽰ stays in the CMap")
        #expect(try Self.radicalDestinations(in: data, keeping: [0x2F70]) == 0, "everything else, 頁面 included, is repaired")
        // In the text layer, where PDFKit shows the CMap (see `textLayerReadsTheCMap`).
        guard Self.textLayerReadsTheCMap else { return }
        let text = try #require(PDFDocument(url: url)?.page(at: 0)?.string)
        #expect(text.unicodeScalars.contains("\u{2F70}"), "⽰ stays: \(text)")
        #expect(text.contains("頁面"), "頁面 is still repaired: \(text)")
    }

    // MARK: A radical and its ideograph in one document (mars-dawn-kit#315)

    /// 言 and ⾔, 頁 and ⾴: each pair shares a glyph in every CJK body font.
    static let both = "# 語言\n\n代替「言」的是「⾔」；頁面的部首是 ⾴。\n"

    /// The radical stays a radical and the ideograph stays an ideograph: the radicals are drawn
    /// in `RadicalIsolation`'s font, and only its CMap keeps them.
    @Test(arguments: [ExportLayout.document, .manual, .handout], [DocumentExporter.Paper.a4, .letter])
    func aRadicalDoesNotTurnItsIdeographIntoOne(layout: ExportLayout, paper: DocumentExporter.Paper) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tounicode-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try await DocumentExporter.exportPDF(
            markdown: Self.both, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false, paper: paper,
            layout: layout, inspect: nil
        )
        let cmaps = ManualProbe.cmapDestinations(try Data(contentsOf: url))
        let isolated = cmaps.filter { RadicalIsolation.fontNames.contains($0.font) }
        let body = cmaps.filter { !RadicalIsolation.fontNames.contains($0.font) }
        #expect(Set(isolated.flatMap { ManualProbe.radicals(in: $0.destinations) }) == [0x2F94, 0x2FB4],
                "the written radicals stay radicals: \(cmaps.map(\.font))")
        for font in body {
            #expect(ManualProbe.radicals(in: font.destinations).isEmpty,
                    "\(font.font) keeps \(ManualProbe.radicals(in: font.destinations).map { String($0, radix: 16) })")
        }
        #expect(body.contains { $0.destinations.contains(0x8A00) }, "言 is U+8A00 in a body font")
        #expect(body.contains { $0.destinations.contains(0x9801) }, "頁 is U+9801 in a body font")

        guard Self.textLayerReadsTheCMap else { return }
        let document = try #require(PDFDocument(url: url))
        let text = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined()
        #expect(text.contains("代替「言」的是「⾔」"), "\(text)")
        #expect(text.contains("頁面的部首是 ⾴"), "\(text)")
    }

    /// A PDF with nothing to repair is left byte for byte as printed: no update is appended.
    @Test func anExportWithNoRadicalsGetsNoUpdate() async throws {
        let url = try await export("# Plain\n\nEnglish only, and 中國 with no radical twins.\n", theme: .dawn)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        #expect(data.range(of: Data("/Prev".utf8)) == nil)
        #expect(Self.startXrefCount(data) == 1)
    }

    // MARK: The update itself, on PDFs drawn directly

    /// Glyph runs drawn with no Unicode, as WebKit's print path draws them: CoreGraphics then
    /// writes the radical into the ToUnicode CMap for every shared glyph.
    static func glyphRunPDF(_ runs: [(font: String, text: String)]) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        context.beginPDFPage(nil)
        for (line, run) in runs.enumerated() {
            let font = CTFontCreateWithName(run.font as CFString, 20, nil)
            let characters = Array(run.text.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: characters.count)
            CTFontGetGlyphsForCharacters(font, characters, &glyphs, characters.count)
            var positions = (0..<glyphs.count).map { CGPoint(x: 30 + CGFloat($0) * 22, y: 780 - CGFloat(line) * 40) }
            CTFontDrawGlyphs(font, glyphs, &positions, glyphs.count, context)
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    static func startXrefCount(_ data: Data) -> Int {
        String(decoding: data, as: UTF8.self).components(separatedBy: "startxref").count - 1
    }

    /// Two fonts, so two CMaps: both are repaired, as an incremental update whose structure is
    /// checked entry by entry, and every page draws exactly as before.
    @Test func theRepairIsAValidIncrementalUpdateThatDrawsIdentically() throws {
        let original = Self.glyphRunPDF([("PingFangTC-Regular", "頁面目文示"), ("STSongti-TC-Regular", "言一車馬")])
        #expect(try Self.radicalDestinations(in: original) >= 9, "precondition: the drawn PDF's CMaps map to radicals")
        if Self.textLayerReadsTheCMap {
            let before = try #require(PDFDocument(data: original)?.page(at: 0)?.string)
            #expect(!Self.radicals(in: before).isEmpty, "precondition: the drawn PDF has radicals in its text layer")
        }

        let (repaired, outcome) = ToUnicodeRepair.repair(original, source: "")
        guard case .repaired(let cmaps, let mappings) = outcome else {
            Issue.record("expected a repair, got \(outcome)")
            return
        }
        #expect(cmaps == 2, "one CMap per font")
        #expect(mappings >= 9)

        // Incremental: the original bytes are an exact prefix.
        #expect(repaired.prefix(original.count) == original)
        // The chain: the new startxref names an xref section whose entries point at `n g obj`,
        // and whose trailer's /Prev is the original startxref.
        let originalStart = try #require(ToUnicodeRepair.lastStartXref([UInt8](original)))
        let newStart = try #require(ToUnicodeRepair.lastStartXref([UInt8](repaired)))
        #expect(newStart > original.count - 1)
        let table = try #require(ToUnicodeRepair.XrefTable([UInt8](repaired), at: newStart))
        #expect(table.entries.count == 2)
        for (number, entry) in table.entries {
            let head = String(decoding: repaired[entry.offset..<(entry.offset + 20)], as: UTF8.self)
            #expect(head.hasPrefix("\(number) \(entry.generation) obj"), "entry \(number) points at its object")
        }
        #expect(table.trailer.contains("/Prev \(originalStart)"))
        #expect(table.trailer.contains("/Root"))

        // Its CMaps have no radical destinations left, it opens, reads as the ideographs, and
        // draws the same.
        #expect(try Self.radicalDestinations(in: repaired) == 0)
        let after = try #require(PDFDocument(data: repaired))
        let text = try #require(after.page(at: 0)?.string)
        #expect(Self.radicals(in: text).isEmpty, "\(text)")
        #expect("頁面目文示言一車馬".allSatisfy { text.contains($0) }, "\(text)")
        let beforePage = try #require(PDFDocument(data: original)?.page(at: 0))
        #expect(Self.differingBytes(Self.raster(beforePage), Self.raster(try #require(after.page(at: 0)))) == 0)
        // The raster comparison can see a difference: a page with other text differs.
        let other = try #require(PDFDocument(data: Self.glyphRunPDF([("PingFangTC-Regular", "中國字")]))?.page(at: 0))
        #expect(Self.differingBytes(Self.raster(beforePage), Self.raster(other)) > 0)
    }

    @Test func aDrawnPDFWithNoRadicalsIsReturnedAsItIs() {
        let original = Self.glyphRunPDF([("PingFangTC-Regular", "中國字"), ("Helvetica", "Plain")])
        let (result, outcome) = ToUnicodeRepair.repair(original, source: "")
        #expect(result == original)
        #expect(outcome == .unchanged("no radical destinations"))
    }

    /// Input it doesn't understand is left exactly as it is.
    @Test func unexpectedInputIsLeftAsItIs() {
        for input in [Data(), Data("not a pdf".utf8), Data("%PDF-1.7\n1 0 obj\n<<>>\nendobj\nstartxref\n9\n%%EOF\n".utf8)] {
            let (result, outcome) = ToUnicodeRepair.repair(input, source: "")
            #expect(result == input)
            if case .repaired = outcome { Issue.record("repaired unexpected input") }
        }
        // An update already appended (a /Prev in the trailer) isn't stacked on.
        let once = ToUnicodeRepair.repair(Self.glyphRunPDF([("PingFangTC-Regular", "頁面")]), source: "").0
        let (twice, outcome) = ToUnicodeRepair.repair(once, source: "")
        #expect(twice == once)
        #expect(outcome == .unchanged("already updated"))
    }

    // MARK: Generated text (the manual layout's footer, mars-dawn#432 S2)

    /// Text drawn after printing in a font of its own keeps the radicals of that text, not the
    /// document's. The body font draws 頁目 with ⾴ in the source; the generated font draws 頁 and
    /// the radical ⾯, neither of which the source has. Checked on the CMaps themselves: PDFKit's
    /// extraction can read 頁 even where the CMap says ⾴ (spike M3), so it would hide the twin.
    @Test func generatedTextKeepsItsOwnRadicalsInItsOwnFont() throws {
        let body = "PingFangTC-Semibold", footer = "PingFangTC-Regular"
        let original = Self.glyphRunPDF([(body, "頁目"), (footer, "頁⾯")])
        func destinations(_ pdf: Data) -> [String: Set<UInt32>] {
            Dictionary(ManualProbe.cmapDestinations(pdf).map { ($0.font, $0.destinations) }, uniquingKeysWith: { $0.union($1) })
        }
        let names = Set(ToUnicodeRepair.baseFontNames(forToUnicodeIn: [UInt8](original)).values)
        #expect(names == [body, footer], "BaseFont names without subset tags: \(names)")
        let unrepaired = destinations(original)
        #expect(unrepaired[footer]?.isSuperset(of: [0x2FB4, 0x2FAF]) == true, "precondition: the footer font's CMap maps to radicals: \(String(describing: unrepaired[footer]))")
        #expect(unrepaired[body]?.contains(0x2FB4) == true, "precondition: the body font's CMap maps 頁 to ⾴")

        let source = "⾴ 目"
        let generated = ToUnicodeRepair.GeneratedText(fonts: [footer], text: "頁 ⾯")
        let (repaired, outcome) = ToUnicodeRepair.repair(original, source: source, generated: generated)
        guard case .repaired = outcome else {
            Issue.record("expected a repair, got \(outcome)")
            return
        }
        let after = destinations(repaired)
        // The footer: 頁 is the ideograph (its twin is only in the source), ⾯ stays the radical.
        #expect(after[footer]?.contains(0x9801) == true && after[footer]?.contains(0x2FB4) == false, "footer: \(String(describing: after[footer]))")
        #expect(after[footer]?.contains(0x2FAF) == true && after[footer]?.contains(0x9762) == false, "footer: \(String(describing: after[footer]))")
        // The body keeps the source's radical and repairs the rest.
        #expect(after[body]?.contains(0x2FB4) == true && after[body]?.contains(0x76EE) == true, "body: \(String(describing: after[body]))")
        #expect(after[body].map { ManualProbe.radicals(in: $0) } == [0x2FB4], "body: \(String(describing: after[body]))")

        // Control: with the source's keep set for every font (no generated text), the footer
        // reads 頁 as the radical and ⾯ as the ideograph.
        let sourceOnly = destinations(ToUnicodeRepair.repair(original, source: source).0)
        #expect(sourceOnly[footer]?.contains(0x2FB4) == true && sourceOnly[footer]?.contains(0x9762) == true, "control: \(String(describing: sourceOnly[footer]))")
        // A generated font that isn't in the file changes nothing.
        let unknown = ToUnicodeRepair.repair(original, source: source, generated: .init(fonts: ["NoSuchFont-Regular"], text: "頁 ⾯")).0
        #expect(destinations(unknown) == sourceOnly)
    }

    /// The footer the manual layout draws, "n / N" in its own font, maps nothing but ASCII.
    @Test func theFooterFontMapsNoCJK() throws {
        let original = Self.glyphRunPDF([(ManualLayout.footerFontName, "12 / 345"), ("PingFangTC-Regular", "頁")])
        let generated = ToUnicodeRepair.GeneratedText(fonts: [ManualLayout.footerFontName], text: "12 / 345")
        let repaired = ToUnicodeRepair.repair(original, source: "", generated: generated).0
        for cmap in ManualProbe.cmapDestinations(repaired) where cmap.font == ManualLayout.footerFontName {
            #expect(cmap.destinations.allSatisfy { $0 < 0x80 }, "\(cmap.destinations.sorted())")
        }
        #expect(ManualProbe.cmapDestinations(repaired).first { $0.font == "PingFangTC-Regular" }?.destinations.contains(0x9801) == true)
    }

    // MARK: CMap syntax

    @Test func bfcharBfrangeAndArraysAreAllRewritten() throws {
        let cmap = """
        /CIDInit /ProcSet findresource begin
        begincmap
        1 begincodespacerange
        <00> <ff>
        endcodespacerange
        2 beginbfchar
        <01> <2fb4>
        <02> <0041>
        endbfchar
        2 beginbfrange
        <03> <05> <2f6b>
        <06> <07> [<2f70> <4e2d>]
        endbfrange
        endcmap
        CMapName currentdict /CMap defineresource pop
        end
        """
        let (rewritten, changes) = try #require(ToUnicodeRepair.rewriteCMap(cmap, keeping: []))
        // 2FB4→9801 (頁); the range 2F6B,2F6C,2F6D→ 7528?, 76EE(目), 77DB; 2F70→793A (示).
        #expect(rewritten.contains("<01> <9801>"))
        #expect(rewritten.contains("<02> <0041>"))
        #expect(rewritten.contains("<04> <76ee>"), "the middle of a range is rewritten: \(rewritten)")
        #expect(rewritten.contains("<06> <793a>"))
        #expect(rewritten.contains("<07> <4e2d>"))
        #expect(changes == 5)
        #expect(rewritten.hasPrefix("/CIDInit"))
        #expect(rewritten.contains("endcmap\nCMapName"))
        // Keeping a radical the source contains leaves that one alone.
        let (kept, keptChanges) = try #require(ToUnicodeRepair.rewriteCMap(cmap, keeping: [0x2F70]))
        #expect(kept.contains("<06> <2f70>"))
        #expect(keptChanges == 4)
    }

    @Test func cmapSyntaxItDoesNotKnowIsRefused() {
        // Something other than whitespace between mapping blocks: not rewritten.
        #expect(ToUnicodeRepair.rewriteCMap("1 beginbfchar\n<01> <2fb4>\nendbfchar\n1 begincidrange\n<00> <ff> 1\nendcidrange\n1 beginbfchar\n<02> <2fb4>\nendbfchar\n", keeping: []) == nil)
        #expect(ToUnicodeRepair.rewriteCMap("1 beginbfchar\n<01> /notahex\nendbfchar\n", keeping: []) == nil)
    }

    // MARK: Size limits

    /// A bfrange whose destination is an array of `count` copies of one non-radical code point,
    /// covering the codes 0 through `count - 1`. The array form never overflows the destination,
    /// so only the range-size cap can refuse it.
    private static func arrayRange(count: Int) -> String {
        let hi = String(count - 1, radix: 16)
        let items = String(repeating: "<4e00> ", count: count)
        return "1 beginbfrange\n<00000000> <\(String(repeating: "0", count: 8 - hi.count) + hi)> [\(items)]\nendbfrange\n"
    }

    /// A range covers at most 65,536 codes (`hi - lo < 65_536`): 65,536 are rewritten, 65,537
    /// are refused, whichever form the destination takes (literals, not the source's constant).
    @Test func aRangeOf65536CodesIsReadAndOneOf65537IsRefused() throws {
        let (atLimit, atChanges) = try #require(ToUnicodeRepair.rewriteCMap(Self.arrayRange(count: 65_536), keeping: []))
        #expect(atChanges == 0)
        #expect(atLimit == Self.arrayRange(count: 65_536))
        #expect(ToUnicodeRepair.rewriteCMap(Self.arrayRange(count: 65_537), keeping: []) == nil)

        // The same boundary with a single starting destination: codes 0 through 0xFFFF map to
        // the code points 0 through 0xFFFF, which include the radicals, so it is rewritten.
        let full = "1 beginbfrange\n<00000000> <0000ffff> <0000>\nendbfrange\n"
        let (_, changes) = try #require(ToUnicodeRepair.rewriteCMap(full, keeping: []))
        #expect(changes > 0)
        let over = "1 beginbfrange\n<00000000> <00010000> <0000>\nendbfrange\n"
        #expect(ToUnicodeRepair.rewriteCMap(over, keeping: []) == nil)
    }

    /// The mappings of all blocks together are capped at 200,000: exactly that many are read,
    /// one more is refused. Ranges starting at <4e00> never reach a radical, so the accepted
    /// case comes back unchanged and costs no rewrite.
    @Test func twoHundredThousandMappingsAreReadAndOneMoreIsRefused() throws {
        // 4 x 40,000 + 39,999 + 1 = 200,000 codes in one block.
        let ranges = (0..<4).map { block -> String in
            String(format: "<%08x> <%08x> <4e00>\n", block * 0x10000, block * 0x10000 + 39_999)
        }.joined() + "<00040000> <00049c3e> <4e00>\n" + "<00050000> <00050000> <4e00>\n"
        #expect(0x49c3e - 0x40000 + 1 == 39_999)
        let atLimit = "5 beginbfrange\n" + ranges + "endbfrange\n"
        let result = try #require(ToUnicodeRepair.rewriteCMap(atLimit, keeping: []))
        #expect(result.0 == atLimit)
        #expect(result.1 == 0)

        let overLimit = "6 beginbfrange\n" + ranges + "<00060000> <00060000> <4e00>\nendbfrange\n"
        #expect(ToUnicodeRepair.rewriteCMap(overLimit, keeping: []) == nil)
    }

    // MARK: Raster

    static func raster(_ page: PDFPage) -> [UInt8] {
        let box = page.bounds(for: .mediaBox)
        let width = Int(box.width * 2), height = Int(box.height * 2)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.setFillColor(.white)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: 2, y: 2)
            page.draw(with: .mediaBox, to: context)
        }
        return pixels
    }

    static func differingBytes(_ a: [UInt8], _ b: [UInt8]) -> Int {
        guard a.count == b.count else { return max(a.count, b.count) }
        return zip(a, b).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
    }
}
#endif
