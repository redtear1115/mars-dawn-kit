import CryptoKit
import Foundation
import Testing
@testable import MarsDawnKit

/// Ordinary output must not have moved: the digest below was taken at 0.2.0 (7f7f18d), before the
/// escapers were rewritten on bytes. The corpus holds no joining scalars, which are the only
/// inputs whose output this hotfix is meant to change.
struct RendererDigestTests {
    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Markdown fragments, none of which contains a scalar that joins its neighbour.
    static let pieces = [
        "# ", "## ", "###### ", "\n", "\n\n", " ", "  ", "\t", "text", "Ünïcödé", "日本語", "😀", "🚀",
        "<", ">", "&", "\"", "'", "&lt;", "&amp;", "&quot;", "&#39;", "&#x3C;", "&copy;", "&nbsp;",
        "`", "``", "```", "```swift\n", "```mermaid\n", "```c++ extra\n", "```a\"b\n", "~~~\n",
        "[link](https://example.com \"ti\\\"t<le>\")", "[x](javascript:alert(1))", "[y](JAVA\tSCRIPT:x)",
        "![alt <b>](img/a.png 'ti\"tle')", "![i](data:image/png;base64,AA)", "![s](data:image/svg+xml,x)",
        "![r](marsdawn-asset://doc/a.png)", "[m](mailto:a@b.c)", "[rel](docs/a:b.md)", "[q](?a:b)", "[h](#x:y)",
        "<div>", "</div>", "<link rel=preconnect href=//x>", "<iframe src=x></iframe>", "<LINK/>", "<embed>",
        "<span title=\"a>b\">s</span>", "<!-- c -->", "*", "**", "_", "~~", "- ", "1. ", "> ",
        "| a | b |\n|--|--|\n| 1 | 2 |\n", "- [x] ", "---\n", "\\<", "\\*", "<http://auto.link/?a=<b>>",
        "<a@b.c>", "``` \n", "    code <x>\n", "[ref]", "[ref]: /url \"t&\"\n",
    ]

    /// Strings for the escapers, the URL sanitizer and the raw-HTML rename.
    static let alphabet = [
        "a", "Z", "0", " ", "<", ">", "&", "\"", "'", ":", "/", "?", "#", "é", "日", "😀", "\t", "\n", "\r\n",
        "=", ";", "%", "\\", "`", "data", "image/", "svg", "javascript", "HTTP", "mailto", "marsdawn-asset",
        "+", ".", "-", "x-", "<link", "</LINK ", "<iframe/", "<objective", "embed>",
    ]

    /// True when the renderer reads the document as front matter: line 1 is exactly `---`, a
    /// later line is exactly `---` or `...`, and at least one line between them isn't blank.
    /// Written out here rather than calling `FrontMatter`, so the same helper can run against
    /// a pre-front-matter build to take the reference digest.
    ///
    /// Lines break at LF and CR only, as CommonMark and `LineScanner` do. `Character.isNewline`
    /// would also break at U+2028, U+2029 and U+0085, and this helper would then disagree with
    /// the splitter the moment one appeared in the corpus.
    static func hasFrontMatter(_ document: String) -> Bool {
        var lines = document.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        guard lines.first == "---" else { return false }
        lines.removeFirst()
        guard let closing = lines.firstIndex(where: { $0 == "---" || $0 == "..." }) else { return false }
        return lines[..<closing].contains { !$0.allSatisfy { $0 == " " || $0 == "\t" } }
    }

    static func digest(documents: Int, strings: Int) -> String {
        var rng = SplitMix64(state: 0x0D15_EA5E)
        var hasher = SHA256()
        func feed(_ value: String) {
            var length = UInt64(value.utf8.count).littleEndian
            withUnsafeBytes(of: &length) { hasher.update(data: Data($0)) }
            hasher.update(data: Data(value.utf8))
        }
        let options = MarkdownRenderer.Options {
            DocumentAssetSchemeHandler.previewURL(forImageSource: $0, hasBaseDirectory: true) ?? $0
        }
        for _ in 0..<documents {
            var document = ""
            for _ in 0..<Int.random(in: 1...40, using: &rng) {
                document += pieces.randomElement(using: &rng)!
            }
            // Front matter is the one group F1 is allowed to change; FrontMatterTests cover it.
            guard !Self.hasFrontMatter(document) else { continue }
            feed(MarkdownRenderer.render(document))
            feed(MarkdownRenderer.render(document, options: options))
        }
        for _ in 0..<strings {
            var string = ""
            for _ in 0..<Int.random(in: 0...24, using: &rng) {
                string += alphabet.randomElement(using: &rng)!
            }
            feed(escapeHTML(string))
            feed(escapeAttribute(string))
            feed(sanitizedURL(string, allowData: false))
            feed(sanitizedURL(string, allowData: true))
            feed(neutralizingLinkTags(string))
            feed(DocumentAssetSchemeHandler.previewURL(forImageSource: string, hasBaseDirectory: true) ?? "<nil>")
            feed(slugify(string))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Taken on kit main 851b564, the commit before F1, with this same corpus and skip rule.
    /// The 0.2.0 value it replaces was e9ee39be…3b7ef, over a corpus that still rendered
    /// front-matter documents as ordinary Markdown.
    ///
    /// Retaken for #14 (headings with nothing to slug get `section`, not an empty `id`). The
    /// value before was c9b2044a…2b772f. Every render of this corpus was dumped on 8a42c9a and
    /// with the fix and diffed: 220 of the 7,996 renders changed, every one only in a heading
    /// `id`, and every changed `id` had been empty. The new output has no empty `id`.
    /// Re-checked for the two- and three-pass rules (#48 rounds 2 and 3): each dump is
    /// byte-identical to the first rule's, so the value stands.
    ///
    /// Retaken for #130 (a fence's language is read before `=` or `!`, for HackMD's `js=101`).
    /// The value before was 02ad803e…6ecdd0. Every render was dumped before and after and diffed:
    /// 38 of the 7,996 renders changed, every one only in a `<code class="language-…">`
    /// attribute whose info string held a `!` or `=` (e.g. "```![i](data:…" lost `language-idata…`),
    /// and the rest of each changed line is byte-identical.
    ///
    /// Re-checked for the CJK soft-break join (#129), the one change that alters default output
    /// for CJK text. Every render of this corpus (3,998 documents, each rendered twice) was
    /// dumped on a0e9792 (before #130) and with the change and diffed: the two dumps are byte-identical, so the
    /// value stands. That is not for want of CJK: the corpus has `日本語`, but never as the last
    /// and the first characters of two lines of one paragraph (no document holds `日本語\n日本語`),
    /// which is the only place the join changes anything. `SoftBreakTests` covers it instead.
    ///
    /// Re-checked for `==mark==`, `^sup^` and `~sub~` (#133), which is the one change meant for
    /// single tildes (they were `<del>`, now `<sub>`). Every render of this corpus (3,998
    /// documents, each rendered twice) was dumped on a0e9792 (before #130) and with the change and diffed: the
    /// two dumps are byte-identical, so the value stands. The corpus has `~~` pieces but never a
    /// single `~`, `=` or `^` piece. A first version that read each `Strikethrough` node's source
    /// range changed 3 documents (6 renders), every one a `~~x~~` that became `<sub>`: cmark gives
    /// the inlines of a paragraph that began with link reference definitions the wrong line.
    /// That is why `SourceBytes.isSingleTilde` checks both ends of the range.
    ///
    /// Retaken for Mermaid error lines (mars-dawn-website#475): a Mermaid fence that starts with a
    /// blank line now gets one more line break after `<pre class="mermaid-source">`, which the
    /// HTML parser drops, so the blank line survives. The value before was ce233c6d…a554c7. 4 of
    /// the 7,996 renders changed, and with that one line break taken back out the digest is the
    /// old one again.
    @Test func ordinaryOutputMatchesTheDigestBeforeFrontMatter() {
        #expect(Self.digest(documents: 4000, strings: 20000)
            == "48c727f66d888e134f7734743f73f0000cbd9c2556359741e950ab0fe52e029f")
    }

    /// The skip has to be exercising something, or the digest above would prove nothing about
    /// front matter being the only change. Only a handful of generated documents happen to
    /// start with `---`, so nearly the whole corpus still guards ordinary output;
    /// `FrontMatterTests` is what covers front matter itself.
    @Test func theCorpusContainsFrontMatterDocuments() {
        var rng = SplitMix64(state: 0x0D15_EA5E)
        var skipped = 0
        for _ in 0..<4000 {
            var document = ""
            for _ in 0..<Int.random(in: 1...40, using: &rng) {
                document += Self.pieces.randomElement(using: &rng)!
            }
            if Self.hasFrontMatter(document) { skipped += 1 }
        }
        #expect(skipped > 0)
        // The helper agrees with the real splitter on every generated document.
        var check = SplitMix64(state: 0x0D15_EA5E)
        for _ in 0..<4000 {
            var document = ""
            for _ in 0..<Int.random(in: 1...40, using: &check) {
                document += Self.pieces.randomElement(using: &check)!
            }
            #expect(Self.hasFrontMatter(document) == (FrontMatter.split(document).frontMatter != nil))
        }
    }
}
