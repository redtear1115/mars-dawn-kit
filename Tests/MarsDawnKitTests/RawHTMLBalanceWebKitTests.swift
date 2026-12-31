#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit
@testable import MarsDawnKit

private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private enum RawHTMLTestVocabulary {
    static let allowedNames: [String] = [
        "a", "abbr", "area", "article", "aside", "audio",
        "b", "bdi", "bdo", "big", "blockquote", "br",
        "caption", "center", "cite", "code", "col", "colgroup",
        "data", "del", "details", "dfn", "div", "dl", "dt", "dd",
        "em", "figcaption", "figure", "font", "footer",
        "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr",
        "i", "img", "input", "ins", "kbd", "li",
        "main", "mark", "nav", "ol", "p", "picture", "pre", "q",
        "rp", "rt", "ruby", "s", "samp", "section", "small", "source",
        "span", "strike", "strong", "sub", "summary", "sup",
        "table", "tbody", "td", "tfoot", "th", "thead", "time", "tr", "track", "tt",
        "u", "ul", "var", "video", "wbr",
        ContentLanguage.markerElement,
    ] + neutralizedRawHTMLTags.map { "x-md-\($0)" }

    static let disallowedNames: [String] = [
        "svg", "math", "noscript", "form", "button", "select", "style", "script", "textarea", "template",
    ]

    static let allNames: [String] = allowedNames + disallowedNames

    static let voidNames: Set<String> = [
        "area", "br", "col", "hr", "img", "input", "source", "track", "wbr",
    ]

    static let nonColVoidNames: [String] = [
        "area", "br", "hr", "img", "input", "source", "track", "wbr",
    ]

    static let generalContainers: [String] = [
        "div", "span", "p", "section", "article", "aside", "blockquote", "details", "summary",
        "b", "i", "em", "strong", "a", "h1", "h2", "h3", "code", "pre", "mark", "sub", "sup",
        "ul", "ol", "dl", "ruby", "table", "figure", "figcaption", "font",
        ContentLanguage.markerElement, "x-md-iframe", "x-md-link",
    ]

    static let attributes: [String] = [
        "", "", "",
        " class=\"x\"",
        " data-a='1 < 2'",
        " title=\"a > b\"",
        " disabled",
        " href=https://example.com/",
        " b=",
        " data-v=foo/bar",
        " style=\"color:red\"",
    ]

    static let textSnippets: [String] = [
        "hello", "a & b", "1 < 2", "x > y", "  \n\t ", "&amp;", "foo", "bar",
    ]

    static let comments: [String] = [
        "<!-- ok -->", "<!-- <div> -->", "<!-->", "<!--->", "<!-- end --!>", "<!-- unterminated",
        "<!d>", "<!do>", "<!x>", "<?d x>",
    ]

    static let strayEndTags: [String] = [
        "</div>", "</p>", "</br>", "</td>", "</a>", "</svg>", "</form>", "</li>",
    ]
}

private struct RandomHTMLGenerator {
    var rng: SplitMix64

    init(seed: UInt64) {
        rng = SplitMix64(seed: seed)
    }

    private mutating func pick<T>(_ list: [T]) -> T {
        let index = Int(rng.next() % UInt64(list.count))
        return list[index]
    }

    private mutating func chance(_ percent: Int) -> Bool {
        Int(rng.next() % 100) < percent
    }

    private mutating func maybeUppercase(_ name: String) -> String {
        chance(15) ? name.uppercased() : name
    }

    mutating func structuredFragment() -> String {
        let count = Int(rng.next() % 3) + 1
        var out = ""
        for _ in 0..<count {
            out += structuredNode(depth: 0)
        }
        return out
    }

    private mutating func structuredNode(depth: Int) -> String {
        let roll = Int(rng.next() % 100)
        if depth >= 3 || roll < 20 {
            return pick(RawHTMLTestVocabulary.textSnippets)
        }
        if roll < 32 {
            let tag = maybeUppercase(pick(RawHTMLTestVocabulary.nonColVoidNames))
            let attr = pick(RawHTMLTestVocabulary.attributes)
            return chance(30) ? "<\(tag)\(attr)/>" : "<\(tag)\(attr)>"
        }
        if roll < 42 {
            return pick(RawHTMLTestVocabulary.comments)
        }
        if roll < 48 {
            return pick(RawHTMLTestVocabulary.strayEndTags)
        }
        if roll < 56 {
            let tag = pick(RawHTMLTestVocabulary.disallowedNames)
            let attr = pick(RawHTMLTestVocabulary.attributes)
            return "<\(tag)\(attr)>\(structuredNode(depth: depth + 1))</\(tag)>"
        }
        return structuredContainer(depth: depth)
    }

    private mutating func structuredContainer(depth: Int) -> String {
        let tag = pick(RawHTMLTestVocabulary.generalContainers)
        let openTag = maybeUppercase(tag)
        let closeTag = maybeUppercase(tag)
        let attr = pick(RawHTMLTestVocabulary.attributes)
        if chance(4) { return "<\(openTag)\(attr)/>" }

        let inner: String
        switch tag {
        case "ul", "ol":
            inner = listInner(depth: depth)
        case "dl":
            inner = dlInner(depth: depth)
        case "ruby":
            inner = rubyInner(depth: depth)
        case "table":
            inner = tableInner(depth: depth)
        default:
            let childCount = Int(rng.next() % 3)
            var body = ""
            for _ in 0..<childCount { body += structuredNode(depth: depth + 1) }
            inner = body
        }
        if chance(5) { return "<\(openTag)\(attr)>\(inner)" }
        return "<\(openTag)\(attr)>\(inner)</\(closeTag)>"
    }

    private mutating func listInner(depth: Int) -> String {
        let items = Int(rng.next() % 2) + 1
        var out = ""
        for _ in 0..<items {
            out += "<li>\(structuredNode(depth: depth + 1))</li>"
        }
        return out
    }

    private mutating func dlInner(depth: Int) -> String {
        "<dt>\(structuredNode(depth: depth + 1))</dt><dd>\(structuredNode(depth: depth + 1))</dd>"
    }

    private mutating func rubyInner(depth: Int) -> String {
        "\(pick(RawHTMLTestVocabulary.textSnippets))<rp>(</rp><rt>\(structuredNode(depth: depth + 1))</rt><rp>)</rp>"
    }

    private mutating func tableInner(depth: Int) -> String {
        if chance(15) {
            return "\(pick(RawHTMLTestVocabulary.textSnippets))<tbody><tr><td>x</td></tr></tbody>"
        }
        var out = chance(50) ? "\n<!-- c -->\n" : ""
        if chance(30) { out += "<caption>\(structuredNode(depth: depth + 1))</caption>" }
        if chance(30) { out += "<colgroup><col><col></colgroup>" }
        let section = pick(["thead", "tbody", "tfoot"])
        let cell = section == "thead" ? "th" : "td"
        out += "<\(section)>\n<tr><\(cell)>\(structuredNode(depth: depth + 1))</\(cell)></tr>\n</\(section)>"
        return out
    }

    mutating func tokenSoupFragment() -> String {
        let tokens = Int(rng.next() % 8) + 1
        var out = ""
        for _ in 0..<tokens {
            let roll = Int(rng.next() % 100)
            if roll < 30 {
                let tag = maybeUppercase(pick(RawHTMLTestVocabulary.allNames))
                let attr = pick(RawHTMLTestVocabulary.attributes)
                out += chance(20) ? "<\(tag)\(attr)/>" : "<\(tag)\(attr)>"
            } else if roll < 60 {
                let tag = maybeUppercase(pick(RawHTMLTestVocabulary.allNames))
                out += "</\(tag)>"
            } else if roll < 80 {
                out += pick(RawHTMLTestVocabulary.textSnippets)
            } else {
                out += pick(RawHTMLTestVocabulary.comments)
            }
        }
        return out
    }
}

/// Verifies `RawHTMLBalance.isSelfContained` against real WebKit HTML5 fragment parsing.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct RawHTMLBalanceWebKitTests {
    /// Rich sentinel covering phrasing/formatting, forms, tables, lists, headings and plain text.
    private static let sentinel =
        "<p><b>b</b><i>i</i><a href=\"#\">a</a> t</p>"
        + "<form><input></form>"
        + "<table><tbody><tr><td>c</td></tr></tbody></table>"
        + "<ul><li>i</li></ul>"
        + "<h1>h</h1>t"

    private static let checkArrayScript = """
    function parse(s) {
      const t = document.createElement("template");
      t.innerHTML = s;
      return t;
    }
    const parsedSentinel = parse(sentinel).innerHTML;
    const failed = [];
    for (const fragment of fragments) {
      if (parse(fragment + sentinel).innerHTML !== parse(fragment).innerHTML + parsedSentinel) {
        failed.push(fragment);
        if (failed.length >= 20) break;
      }
    }
    return failed;
    """

    private static let checkJoinedScript = """
    function parse(s) {
      const t = document.createElement("template");
      t.innerHTML = s;
      return t;
    }
    const parsedSentinel = parse(sentinel).innerHTML;
    const failed = [];
    for (const fragment of joined.split("\\n")) {
      if (parse(fragment + sentinel).innerHTML !== parse(fragment).innerHTML + parsedSentinel) {
        failed.push(fragment);
        if (failed.length >= 20) break;
      }
    }
    return failed;
    """

    private func loadedPreview() async throws -> PreviewWKWebView {
        let webView = PreviewWKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 800),
                                       configuration: PreviewWebView.makeConfiguration())
        webView.applyContentRuleList(try await PreviewContentRules.ruleList(allowRemoteImages: false))
        #expect(webView.load(URLRequest(url: PreviewSchemeHandler.pageURL(theme: .dawn))) != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!webView.isLoading)
        return webView
    }

    private func failingFragments(in fragments: [String], webView: PreviewWKWebView) async throws -> [String] {
        guard !fragments.isEmpty else { return [] }
        var failures: [String] = []
        let batchSize = 5_000
        var start = 0
        while start < fragments.count {
            let end = min(start + batchSize, fragments.count)
            let batch = Array(fragments[start..<end])
            let result = try await webView.callAsyncJavaScript(
                Self.checkArrayScript,
                arguments: ["fragments": batch, "sentinel": Self.sentinel],
                contentWorld: .page
            )
            let batchFailures = try #require(result as? [String])
            failures.append(contentsOf: batchFailures)
            if failures.count >= 20 { break }
            start = end
        }
        return failures
    }

    private func failingJoined(_ joined: String, webView: PreviewWKWebView) async throws -> [String] {
        let result = try await webView.callAsyncJavaScript(
            Self.checkJoinedScript,
            arguments: ["joined": joined, "sentinel": Self.sentinel],
            contentWorld: .page
        )
        return try #require(result as? [String])
    }

    private func flushExhaustiveBatch(
        _ batch: inout [String],
        failures: inout [String],
        webView: PreviewWKWebView
    ) async throws {
        guard !batch.isEmpty else { return }
        let joined = batch.joined(separator: "\n")
        batch.removeAll(keepingCapacity: true)
        failures.append(contentsOf: try await failingJoined(joined, webView: webView))
    }

    @Test func harnessDetectsKnownLeaksInWebKit() async throws {
        let webView = try await loadedPreview()
        let reproMarkdowns = [
            "<noscript><div></noscript>\n",
            "x <form><table><form></form></table></form> y\n",
            "<svg><font color=\"red\"></font><style/></svg>\n",
            "<svg><title><style><!--</style><div>--></style></title></svg>\n",
            "<div><svg><font color=\"red\"></font><a/></svg></div>\n",
        ]
        // A short declaration at the end of a fragment is dropped by WebKit, but not mid-document.
        let fragments = reproMarkdowns.map { MarkdownRenderer.render($0) } + ["<!d>", "<b>x</b><!dt>"]
        for fragment in fragments {
            #expect(!RawHTMLBalance.isSelfContained(fragment), "expected rejected: \(fragment)")
        }
        let failures = try await failingFragments(in: fragments, webView: webView)
        #expect(failures.count == fragments.count, "harness missed leaks; failed \(failures.count)/\(fragments.count): \(failures)")
    }

    private func collectExhaustivePairs(
        names: [String],
        allowedCount: Int,
        isVoid: [Bool],
        openTag: [String],
        closeTag: [String],
        leafTag: [String]
    ) -> (accepted: [String], disallowed: [String]) {
        var accepted: [String] = []
        var disallowed: [String] = []
        for a in names.indices {
            let single = leafTag[a]
            if RawHTMLBalance.isSelfContained(single) {
                if a >= allowedCount { disallowed.append(single) }
                accepted.append(single)
            }
            for b in names.indices {
                let fragment = isVoid[a] ? openTag[a] + leafTag[b] : openTag[a] + leafTag[b] + closeTag[a]
                if RawHTMLBalance.isSelfContained(fragment) {
                    if a >= allowedCount || b >= allowedCount { disallowed.append(fragment) }
                    accepted.append(fragment)
                }
            }
        }
        return (accepted, disallowed)
    }

    @Test func exhaustiveTwoAndThreeElementCombinationsMatchWebKit() async throws {
        let webView = try await loadedPreview()
        let names = RawHTMLTestVocabulary.allNames
        let allowedCount = RawHTMLTestVocabulary.allowedNames.count
        let isVoid = names.map { RawHTMLTestVocabulary.voidNames.contains($0) }
        let openTag = names.map { "<\($0)>" }
        let closeTag = names.map { "</\($0)>" }
        let leafTag = names.indices.map { isVoid[$0] ? openTag[$0] : openTag[$0] + closeTag[$0] }

        let pairs = collectExhaustivePairs(
            names: names, allowedCount: allowedCount, isVoid: isVoid,
            openTag: openTag, closeTag: closeTag, leafTag: leafTag
        )
        var batch = pairs.accepted
        batch.reserveCapacity(50_000)
        var acceptedCount = pairs.accepted.count
        var disallowedAccepted = pairs.disallowed
        var failures: [String] = []

        // All `<A><B></B><C></C></A>` and `<A><B><C></C></B></A>` triples.
        for a in names.indices where !isVoid[a] && failures.isEmpty {
            let openA = openTag[a]
            let closeA = closeTag[a]
            for b in names.indices where failures.isEmpty {
                let leafB = leafTag[b]
                for c in names.indices {
                    let sibling = openA + leafB + leafTag[c] + closeA
                    if RawHTMLBalance.isSelfContained(sibling) {
                        if a >= allowedCount || b >= allowedCount || c >= allowedCount { disallowedAccepted.append(sibling) }
                        acceptedCount += 1
                        batch.append(sibling)
                    }
                    if !isVoid[b] {
                        let nested = openA + openTag[b] + leafTag[c] + closeTag[b] + closeA
                        if RawHTMLBalance.isSelfContained(nested) {
                            if a >= allowedCount || b >= allowedCount || c >= allowedCount { disallowedAccepted.append(nested) }
                            acceptedCount += 1
                            batch.append(nested)
                        }
                    }
                }
                if batch.count >= 50_000 {
                    try await flushExhaustiveBatch(&batch, failures: &failures, webView: webView)
                }
            }
        }
        if failures.isEmpty {
            try await flushExhaustiveBatch(&batch, failures: &failures, webView: webView)
        }

        #expect(disallowedAccepted.isEmpty, "disallowed tags accepted: \(disallowedAccepted.prefix(10))")
        #expect(acceptedCount > 100_000, "expected large self-contained set, got \(acceptedCount)")
        #expect(failures.isEmpty, "WebKit mismatch for exhaustive fragments: \(failures)")
    }

    @Test func randomNestedFragmentsMatchWebKit() async throws {
        let webView = try await loadedPreview()
        var generator = RandomHTMLGenerator(seed: 0x5EED_806B_A1A4_CE01)
        var accepted: [String] = []
        accepted.reserveCapacity(3_000)

        for _ in 0..<3_000 {
            let fragment = generator.structuredFragment()
            if RawHTMLBalance.isSelfContained(fragment) {
                accepted.append(fragment)
            }
        }
        for _ in 0..<2_000 {
            let fragment = generator.tokenSoupFragment()
            if RawHTMLBalance.isSelfContained(fragment) {
                accepted.append(fragment)
            }
        }

        #expect(accepted.count >= 500, "expected at least 500 self-contained random fragments, got \(accepted.count)")
        let failures = try await failingFragments(in: accepted, webView: webView)
        #expect(failures.isEmpty, "WebKit mismatch for random fragments: \(failures)")
    }
}
#endif
