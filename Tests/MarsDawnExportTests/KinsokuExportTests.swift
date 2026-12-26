#if os(macOS)
import Foundation
import PDFKit
import Testing
@testable import MarsDawnExport
@testable import MarsDawnKit

/// kit #315 R4: no line of an exported Japanese or Chinese PDF starts with a character that
/// kinsoku keeps off a line start.
///
/// Each sample paragraph is one character repeated `prefix` times, the character under test, and a
/// short tail. `prefix` runs over every length from well under one line to well over it, so for
/// every character some paragraph has it exactly where the line wraps.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct KinsokuExportTests {
    static let prefixes = 20..<80

    /// Kept off a line start by `line-break: strict` alone: a small kana or the long vowel mark.
    static let japaneseStrictOnly: [Character] = ["っ", "ゃ", "ー"]
    /// Already kept off by WebKit's default; here so a looser `line-break` can't slip in.
    static let punctuation: [Character] = ["。", "、", "，", "」", "』", "）", "！", "？", "：", "；"]

    static func samples(_ characters: [Character], filler: String) -> String {
        characters.flatMap { character in
            prefixes.map { String(repeating: filler, count: $0) + String(character) + String(repeating: filler, count: 6) }
        }.joined(separator: "\n\n") + "\n"
    }

    struct Export {
        var lines: [String]
        var values: [String: String]
    }

    /// Exports `markdown` and reads back the PDF's lines, plus what `script` (an object of strings)
    /// said about the page. `override` is CSS added to the page before it prints.
    static func export(_ markdown: String, layout: ExportLayout = .document, override: String? = nil,
                       script: String = "({})") async throws -> Export {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kinsoku-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("out.pdf")
        var values: [String: String] = [:]
        _ = try await DocumentExporter.exportPDF(
            markdown: markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false,
            layout: layout,
            inspect: { exporter in
                if let override {
                    _ = try await exporter.webView.evaluateJavaScript(
                        "const s = document.createElement('style'); s.textContent = '\(override)'; document.head.append(s); 0")
                }
                values = try await exporter.webView.evaluateJavaScript(script) as? [String: String] ?? [:]
            }
        )
        let document = try #require(PDFDocument(url: url))
        let lines = (0..<document.pageCount).flatMap { index in
            (document.page(at: index)?.string ?? "").split(separator: "\n").map(String.init)
        }
        return Export(lines: lines, values: values)
    }

    static func offenders(_ lines: [String], _ forbidden: [Character]) -> [String] {
        lines.filter { line in line.first.map(forbidden.contains) ?? false }
    }

    static func expectWrapped(_ lines: [String], _ characters: [Character]) {
        let text = lines.joined()
        let count = characters.count * prefixes.count
        for character in characters {
            #expect(text.filter { $0 == character }.count == prefixes.count, "positive fixture: every \(character) is in the PDF")
        }
        #expect(lines.count > count, "positive fixture: paragraphs wrap (\(lines.count) lines, \(count) paragraphs)")
    }

    @Test func japaneseLinesStartWithNoForbiddenCharacter() async throws {
        let forbidden = Self.japaneseStrictOnly + Self.punctuation
        let export = try await Self.export(Self.samples(forbidden, filler: "あ"))
        Self.expectWrapped(export.lines, forbidden)
        let offenders = Self.offenders(export.lines, forbidden)
        #expect(offenders.isEmpty, "lines starting with a forbidden character: \(offenders)")
    }

    /// The control for the test above: with the default rule put back, the same samples do start
    /// lines with a small kana and ー, so they reach the line ends and the rule is what moves them.
    @Test func withoutStrictTheJapaneseSamplesBreakTheRule() async throws {
        let export = try await Self.export(Self.samples(Self.japaneseStrictOnly, filler: "あ"),
                                           override: "body { line-break: auto !important; }")
        let firsts = Set(Self.offenders(export.lines, Self.japaneseStrictOnly).compactMap(\.first))
        #expect(firsts == Set(Self.japaneseStrictOnly), "offending line starts: \(firsts)")
    }

    /// Traditional Chinese needs no rule of its own: the renderer marks no `lang` for it.
    @Test func chineseLinesStartWithNoForbiddenPunctuation() async throws {
        let export = try await Self.export(Self.samples(Self.punctuation, filler: "字"))
        Self.expectWrapped(export.lines, Self.punctuation)
        let offenders = Self.offenders(export.lines, Self.punctuation)
        #expect(offenders.isEmpty, "lines starting with a forbidden character: \(offenders)")
    }

    static let styles = """
    ({
      body: getComputedStyle(document.body).lineBreak,
      paragraph: getComputedStyle(document.querySelector('#content p')).lineBreak,
      cell: getComputedStyle(document.querySelector('#content td')).lineBreak,
      pre: getComputedStyle(document.querySelector('#content pre code')).lineBreak,
      code: getComputedStyle(document.querySelector('#content p code')).lineBreak,
      cover: getComputedStyle(document.querySelector('body > section') || document.body).lineBreak
    })
    """

    static func page(_ text: String) -> String {
        "---\ntitle: \(text)\n---\n\n# \(text)\n\n\(text) `code`\n\n| a |\n|---|\n| \(text) |\n\n```\n\(text)\n```\n"
    }

    @Test func aJapaneseExportIsStrictOutsideCodeIncludingTheCover() async throws {
        let export = try await Self.export(Self.page("チェックリストです"), layout: .manual, script: Self.styles)
        #expect(export.values == ["body": "strict", "paragraph": "strict", "cell": "strict",
                                  "pre": "auto", "code": "auto", "cover": "strict"], "\(export.values)")
    }

    @Test(arguments: ["Plain English text", "繁體中文的內容"])
    func otherLanguagesKeepTheDefault(_ text: String) async throws {
        let export = try await Self.export(Self.page(text), layout: .manual, script: Self.styles)
        #expect(export.values == ["body": "auto", "paragraph": "auto", "cell": "auto",
                                  "pre": "auto", "code": "auto", "cover": "auto"], "\(export.values)")
    }
}
#endif
