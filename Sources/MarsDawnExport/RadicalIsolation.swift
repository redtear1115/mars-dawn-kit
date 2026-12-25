#if os(macOS)
import CoreText
import Foundation
import WebKit

/// Keeps a radical and its ideograph apart in the text layer when a document has both
/// (mars-dawn-kit#315): "代替「言」, not ⾔".
///
/// A font draws the two with one glyph and a ToUnicode CMap gives a glyph one code point, so the
/// repair (`ToUnicodeRepair`) had to keep the radical for both, and every 言 in the file read as
/// ⾔. Here the radical's own occurrences are drawn in another font, one the body doesn't use, so
/// they get a CMap of their own: that one keeps the radical, the body's is repaired. A radical
/// whose ideograph the page doesn't show is left in the body's font.
enum RadicalIsolation {
    /// The family the isolated radicals are drawn in. Not `Heiti TC`: the handout's footer draws
    /// with STHeitiTC-Light and fonts are told apart by name.
    static let family = "Heiti SC"
    /// Its PostScript names, both weights.
    static let fontNames: Set<String> = ["STHeitiSC-Light", "STHeitiSC-Medium"]

    /// The radicals of `text` the family has a glyph for. One it lacks would fall back to a body
    /// font, so it is left alone.
    static func candidates(in text: String) -> [Unicode.Scalar] {
        let font = CTFontCreateWithName("STHeitiSC-Light" as CFString, 12, nil)
        guard fontNames.contains(CTFontCopyPostScriptName(font) as String) else { return [] }
        return Set(text.unicodeScalars.filter { RadicalEquivalents.unifiedIdeograph[$0.value] != nil }).filter { scalar in
            var characters = Array(String(scalar).utf16)
            var glyphs = [CGGlyph](repeating: 0, count: characters.count)
            return CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count)
        }
    }

    /// For each `[radical, ideograph]` of `pairs` whose ideograph the page shows, wraps every
    /// occurrence of the radical in an element of its own drawn in `family`. Returns those
    /// radicals.
    static let script = """
    const shown = document.body.textContent;
    const wanted = new Set(pairs.filter(([, ideograph]) => shown.includes(ideograph)).map(([radical]) => radical));
    if (!wanted.size) return [];
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    const nodes = [];
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (node.parentElement.closest("script, style")) continue;
      if ([...node.data].some((c) => wanted.has(c))) nodes.push(node);
    }
    for (const node of nodes) {
      const svg = node.parentElement.namespaceURI === "http://www.w3.org/2000/svg";
      const parts = [];
      let plain = "";
      for (const c of node.data) {
        if (!wanted.has(c)) { plain += c; continue; }
        if (plain) parts.push(plain);
        plain = "";
        const own = svg ? document.createElementNS("http://www.w3.org/2000/svg", "tspan") : document.createElement("span");
        own.style.setProperty("font-family", '"' + family + '"', "important");
        own.textContent = c;
        parts.push(own);
      }
      if (plain) parts.push(plain);
      node.replaceWith(...parts);
    }
    return [...wanted];
    """
}

extension DocumentExporter {
    /// Runs `RadicalIsolation.script` for the radicals of `source` and records what it isolated,
    /// for the repair.
    func isolateRadicals(source: String) async throws {
        let pairs = RadicalIsolation.candidates(in: source).compactMap { radical -> [String]? in
            guard let ideograph = RadicalEquivalents.unifiedIdeograph[radical.value].flatMap(Unicode.Scalar.init) else { return nil }
            return [String(radical), String(ideograph)]
        }
        guard !pairs.isEmpty else { return }
        let result = try await webView.callAsyncJavaScript(
            RadicalIsolation.script, arguments: ["pairs": pairs, "family": RadicalIsolation.family],
            in: nil, contentWorld: ManualLayout.world
        )
        let radicals = Set((result as? [String] ?? []).compactMap { $0.unicodeScalars.first?.value })
        guard !radicals.isEmpty else { return }
        isolatedRadicals = .init(fonts: RadicalIsolation.fontNames, radicals: radicals)
    }
}
#endif
