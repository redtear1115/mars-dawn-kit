import Testing
@testable import MarsDawnKit

struct MermaidSVGGateTests {
    struct Case: Sendable, CustomTestStringConvertible {
        let name: String
        let svg: String
        var testDescription: String { name }
    }

    static let acceptedCases: [Case] = [
        Case(name: "minimal svg", svg: "<svg></svg>"),
        Case(name: "trimmed whitespace around root", svg: "  \n\t <svg></svg> \r\n "),
        Case(
            name: "standard namespaces and attributes",
            svg: """
            <svg id="mermaid-1" class="flowchart" xmlns="http://www.w3.org/2000/svg" \
            xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 100 50" \
            role="graphics-document document" aria-roledescription="flowchart-v2" \
            data-id="root" style="max-width: 100px; background-color: rgb(255, 255, 255);">\
            <g transform="translate(10, 10)"><rect x="0" y="0" width="80" height="30" rx="4" ry="4" \
            fill="#fbe9e0" stroke="#ca6c3c" stroke-width="1.5" /></g></svg>
            """
        ),
        Case(
            name: "fragment urls and defs",
            svg: """
            <svg xmlns="http://www.w3.org/2000/svg"><defs>\
            <marker id="arrow" viewBox="0 0 10 10" refX="5" refY="5" markerWidth="6" markerHeight="6" \
            orient="auto-start-reverse" markerUnits="userSpaceOnUse"><path d="M 0 0 L 10 5 L 0 10 z"/></marker>\
            <filter id="drop-shadow"><feDropShadow dx="1" dy="1" stdDeviation="2" flood-opacity="0.2"/></filter>\
            <linearGradient id="grad" x1="0%" y1="0%" x2="100%" y2="0%">\
            <stop offset="0%" stop-color="#fff"/><stop offset="100%" stop-color="#000"/></linearGradient>\
            <clipPath id="clip"><rect x="0" y="0" width="10" height="10"/></clipPath>\
            <symbol id="sym"><circle cx="5" cy="5" r="4"/></symbol></defs>\
            <path d="M0 0 L10 10" marker-end="url(#arrow)" filter="url('#drop-shadow')" \
            clip-path='url("#clip")' fill="url(#grad)"/>\
            <text><textPath href="#p1">a</textPath><textPath xlink:href="#p1">b</textPath></text></svg>
            """
        ),
        Case(
            name: "fragment url with padded whitespace and allowed id punctuation",
            svg: "<svg><rect fill=\"url( '#a-b_c.d:1' )\" filter=\"url( #a )\"/></svg>"
        ),
        Case(
            name: "style element with safe mermaid css",
            svg: """
            <svg id="mermaid-1"><style>\
            #mermaid-1 { font-family: -apple-system, "SF Pro Text", sans-serif; }\
            #mermaid-1 > g .node rect { fill: #fff; filter: url(#drop-shadow); }\
            #mermaid-1 &gt; g { stroke: url('#grad'); }\
            @keyframes dash { to { stroke-dashoffset: 0; } }</style><g></g></svg>
            """
        ),
        Case(
            name: "foreignObject with html labels and void br forms",
            svg: """
            <svg><foreignObject width="120" height="40">\
            <div xmlns="http://www.w3.org/1999/xhtml" style="display: table-cell; white-space: nowrap;">\
            <span class="nodeLabel"><p><b>Bold</b> <i>Italic</i> <em>Em</em> <strong>Strong</strong> \
            <code>x &lt; y &amp; z &gt; 0</code><br>Line 2<br/>Line 3<br />Line 4</p></span>\
            <table><tbody><tr><td>A</td></tr></tbody></table><ul><li>One</li></ul></div>\
            </foreignObject></svg>
            """
        ),
        Case(
            name: "allowed entities and bare and single-quoted attributes",
            svg: """
            <svg data-processed id='m-1'><title>A &amp; B &lt; C &gt; D &quot;E&quot; &apos;F&apos; \
            &nbsp; &#39; &#x27; &#160;</title><text xml:space="preserve"><tspan>ok</tspan></text></svg>
            """
        ),
        Case(
            name: "nested svg icon",
            svg: """
            <svg xmlns="http://www.w3.org/2000/svg"><g><svg viewBox="0 0 24 24" width="24" height="24">\
            <path d="M0 0h24v24H0z"/></svg></g></svg>
            """
        ),
    ]

    static let rejectedCases: [Case] = [
        // Root and framing
        Case(name: "empty string", svg: ""),
        Case(name: "whitespace only", svg: "   \n\t "),
        Case(name: "non-svg root", svg: "<div></div>"),
        Case(name: "self-closing root", svg: "<svg/>"),
        Case(name: "unclosed root", svg: "<svg><g></g>"),
        Case(name: "second root svg", svg: "<svg></svg><svg></svg>"),
        Case(name: "trailing text after root", svg: "<svg></svg>trailing"),
        Case(name: "leading text before root", svg: "leading<svg></svg>"),
        Case(name: "uppercase root tag", svg: "<SVG></SVG>"),

        // Disallowed elements
        Case(name: "script element", svg: "<svg><script>alert(1)</script></svg>"),
        Case(name: "anchor element", svg: "<svg><a href=\"#x\"><text>hi</text></a></svg>"),
        Case(name: "svg image element", svg: "<svg><image href=\"#x\"/></svg>"),
        Case(name: "html img element", svg: "<svg><foreignObject><img src=\"x\"/></foreignObject></svg>"),
        Case(name: "iframe element", svg: "<svg><foreignObject><iframe></iframe></foreignObject></svg>"),
        Case(name: "object element", svg: "<svg><object></object></svg>"),
        Case(name: "embed element", svg: "<svg><embed/></svg>"),
        Case(name: "animate element", svg: "<svg><animate attributeName=\"x\"/></svg>"),
        Case(name: "set element", svg: "<svg><set attributeName=\"x\"/></svg>"),
        Case(name: "link element", svg: "<svg><link/></svg>"),
        Case(name: "meta element", svg: "<svg><meta/></svg>"),
        Case(name: "base element", svg: "<svg><base/></svg>"),
        Case(name: "form element", svg: "<svg><form></form></svg>"),
        Case(name: "input element", svg: "<svg><input/></svg>"),
        Case(name: "math element", svg: "<svg><math></math></svg>"),
        Case(name: "wrong case foreignObject", svg: "<svg><foreignobject></foreignobject></svg>"),
        Case(name: "use element with fragment href", svg: "<svg><use href=\"#a\"/></svg>"),
        Case(name: "nested use inside defs", svg: "<svg><defs><g id=\"a\"><use href=\"#b\"/></g></defs></svg>"),

        // Event handlers and disallowed attributes
        Case(name: "onload attribute", svg: "<svg onload=\"alert(1)\"></svg>"),
        Case(name: "uppercase ONCLICK attribute", svg: "<svg ONCLICK=\"alert(1)\"></svg>"),
        Case(name: "bare onmouseover attribute", svg: "<svg onmouseover></svg>"),
        Case(name: "unknown attribute", svg: "<svg src=\"https://evil.example\"></svg>"),
        Case(name: "non-w3 xmlns", svg: "<svg xmlns=\"https://evil.example/ns\"></svg>"),
        Case(name: "non-w3 xmlns:xlink", svg: "<svg xmlns:xlink=\"https://evil.example/xlink\"></svg>"),
        Case(name: "unknown xmlns prefix", svg: "<svg xmlns:foo=\"http://www.w3.org/2000/svg\"></svg>"),
        Case(name: "bare xmlns", svg: "<svg xmlns></svg>"),
        Case(name: "bare href", svg: "<svg><text><textPath href></textPath></text></svg>"),
        Case(name: "external href", svg: "<svg><text><textPath href=\"https://evil.example/x.svg#a\"></textPath></text></svg>"),
        Case(name: "external xlink:href", svg: "<svg><text><textPath xlink:href=\"https://evil.example/x.svg#a\"></textPath></text></svg>"),
        Case(name: "javascript href", svg: "<svg><text><textPath href=\"javascript:alert(1)\"></textPath></text></svg>"),
        Case(name: "data href", svg: "<svg><text><textPath href=\"data:image/svg+xml,<svg/>\"></textPath></text></svg>"),
        Case(name: "relative href", svg: "<svg><text><textPath href=\"local.svg#a\"></textPath></text></svg>"),
        Case(name: "leading space before hash in href", svg: "<svg><text><textPath href=\" #a\"></textPath></text></svg>"),

        // Attribute syntax
        Case(name: "unquoted attribute value", svg: "<svg id=foo></svg>"),
        Case(name: "duplicate attribute", svg: "<svg id=\"a\" id=\"b\"></svg>"),
        Case(name: "case-variant duplicate attribute", svg: "<svg id=\"a\" ID=\"b\"></svg>"),
        Case(name: "missing whitespace between attributes", svg: "<svg id=\"a\"class=\"b\"></svg>"),
        Case(name: "unclosed attribute quote", svg: "<svg id=\"a></svg>"),
        Case(name: "stray slash in tag", svg: "<svg / id=\"a\"></svg>"),

        // Mutation-XSS and parser-differential shapes
        Case(name: "mXSS img inside style", svg: "<svg><style><img src=x onerror=alert(1)></style></svg>"),
        Case(name: "entity-encoded tag inside style", svg: "<svg><style>&lt;img src=x onerror=alert(1)&gt;</style></svg>"),
        Case(name: "html comment", svg: "<svg><!-- comment --></svg>"),
        Case(name: "cdata section", svg: "<svg><![CDATA[hello]]></svg>"),
        Case(name: "processing instruction before root", svg: "<?xml version=\"1.0\"?><svg></svg>"),
        Case(name: "processing instruction inside root", svg: "<svg><?pi?></svg>"),
        Case(name: "doctype before root", svg: "<!DOCTYPE svg><svg></svg>"),
        Case(name: "stray closing p tag", svg: "<svg></p></svg>"),
        Case(name: "extra closing p trick", svg: "<svg><foreignObject><p>x</p></p></foreignObject></svg>"),
        Case(name: "closing p inside style", svg: "<svg><style></p><img onerror=1></style></svg>"),
        Case(name: "self-closing style", svg: "<svg><style/></svg>"),
        Case(name: "self-closing title", svg: "<svg><title/></svg>"),
        Case(
            name: "self-closing style mXSS in foreignObject",
            svg: "<svg><foreignObject><style/><div title=\"</style><img src=x onerror=alert(1)>\"></div></foreignObject></svg>"
        ),
        Case(
            name: "self-closing title mXSS in foreignObject",
            svg: "<svg><foreignObject><title/><div title=\"</title><img src=x onerror=alert(1)>\"></div></foreignObject></svg>"
        ),
        Case(
            name: "raw less-than in title attribute",
            svg: "<svg><div title=\"</style><img src=x onerror=alert(1)>\"></div></svg>"
        ),
        Case(name: "raw less-than in data attribute", svg: "<svg data-label=\"a<b\"></svg>"),
        Case(name: "child element inside title", svg: "<svg><title><g></g></title></svg>"),
        Case(name: "unbalanced nested tag", svg: "<svg><g></svg>"),
        Case(name: "mismatched close tag", svg: "<svg><g></rect></g></svg>"),
        Case(name: "closing br tag", svg: "<svg></br></svg>"),

        // CSS & attribute value injection
        Case(name: "style external url", svg: "<svg><style>a { background: url(https://evil.example/x); }</style></svg>"),
        Case(name: "style entity-encoded url", svg: "<svg><style>a { background: u&#114;l(https://evil.example/x); }</style></svg>"),
        Case(name: "style hex entity-encoded url", svg: "<svg><style>a { background: u&#x72;l(https://evil.example/x); }</style></svg>"),
        Case(name: "style @import", svg: "<svg><style>@import \"https://evil.example/a.css\";</style></svg>"),
        Case(name: "style @font-face", svg: "<svg><style>@FONT-FACE { font-family: x; }</style></svg>"),
        Case(name: "style image-set", svg: "<svg><style>a { background: image-set(\"x.png\" 1x); }</style></svg>"),
        Case(name: "style image()", svg: "<svg><style>a { background: image(\"x.png\"); }</style></svg>"),
        Case(name: "style src()", svg: "<svg><style>a { background: src(\"x.png\"); }</style></svg>"),
        Case(name: "style expression()", svg: "<svg><style>a { width: expression(alert(1)); }</style></svg>"),
        Case(name: "style -moz-binding", svg: "<svg><style>a { -moz-binding: url(#x); }</style></svg>"),
        Case(name: "style javascript scheme", svg: "<svg><style>a { color: javascript:alert(1); }</style></svg>"),
        Case(name: "style backslash escape", svg: "<svg><style>a { background: \\75rl(https://evil.example); }</style></svg>"),
        Case(name: "style entity-encoded backslash", svg: "<svg><style>a { background: &#92;75rl(https://evil.example); }</style></svg>"),
        Case(name: "style attr external url", svg: "<svg style=\"background: url(https://evil.example)\"></svg>"),
        Case(name: "style attr entity-encoded url", svg: "<svg style=\"background: u&#114;l(https://evil.example)\"></svg>"),
        Case(name: "style attr backslash", svg: "<svg style=\"color: \\72ed\"></svg>"),
        Case(name: "style attr less-than", svg: "<svg style=\"content: '<script>'\"></svg>"),
        Case(name: "style attr entity-encoded less-than", svg: "<svg style=\"content: '&lt;script&gt;'\"></svg>"),
        Case(name: "marker-end external url", svg: "<svg><path marker-end=\"url(https://evil.example/#a)\"/></svg>"),
        Case(name: "presentation attr backslash", svg: "<svg><rect fill=\"\\72ed\"/></svg>"),
        Case(name: "cursor image-set", svg: "<svg><rect cursor=\"image-set('https://x' 1x)\"/></svg>"),
        Case(name: "presentation attr entity-encoded image-set", svg: "<svg><rect cursor=\"im&#97;ge-set('https://x' 1x)\"/></svg>"),
        Case(name: "fill image() function", svg: "<svg><rect fill=\"image('https://x')\"/></svg>"),
        Case(name: "attribute value javascript scheme", svg: "<svg data-x=\"javascript:alert(1)\"></svg>"),
        Case(name: "attribute value entity-encoded javascript", svg: "<svg data-x=\"&#x6a;avascript:alert(1)\"></svg>"),
        Case(name: "attribute value tab-obfuscated javascript", svg: "<svg data-x=\"java&#9;script:alert(1)\"></svg>"),
        Case(name: "attribute value vbscript scheme", svg: "<svg data-x=\"vbscript:msgbox(1)\"></svg>"),
        Case(name: "attribute value data scheme", svg: "<svg data-x=\"data:text/html,hi\"></svg>"),

        // CSS comment/string bypass and fragment URL grammar
        Case(
            name: "style comment url quote bypass with background-image",
            svg: ##"<svg><style>/*url("#*/#p{background-image:url(https://example.invalid/x)!important;display:none}/*")*/</style></svg>"##
        ),
        Case(
            name: "style comment url quote bypass with @import",
            svg: ##"<svg><style>/*url("#*/@import url(https://example.invalid/a.css);/*")*/</style></svg>"##
        ),
        Case(
            name: "style attr comment url quote bypass",
            svg: ##"<svg><rect style='/*url("#*/background:url(https://example.invalid/x);/*")*/'/></svg>"##
        ),
        Case(name: "style comment only", svg: "<svg><style>/* x */a{fill:red}</style></svg>"),
        Case(name: "style attr comment only", svg: "<svg><rect style=\"/* x */fill:red\"/></svg>"),
        Case(name: "style entity-encoded comment opener", svg: "<svg><style>/&#42; x */a{fill:red}</style></svg>"),
        Case(name: "presentation attr comment", svg: "<svg><rect fill=\"/**/red\"/></svg>"),
        Case(
            name: "style css string single-quoted url bypass",
            svg: ##"<svg><style>a{content:"url('#";background:url(https://example.invalid/x);quotes:"')"}</style></svg>"##
        ),
        Case(
            name: "style css string double-quoted url bypass",
            svg: ##"<svg><style>a{content:'url("#';background:url(https://example.invalid/x);quotes:'")'}</style></svg>"##
        ),
        Case(
            name: "style css string uppercase URL bypass",
            svg: ##"<svg><style>a{content:"URL('#";background:URL(https://example.invalid/x);quotes:"')"}</style></svg>"##
        ),
        Case(
            name: "style attr css string entity-quoted url bypass",
            svg: ##"<svg><rect style='content:"url(&#39;#";background:url(https://example.invalid/x);quotes:"&#39;)"'/></svg>"##
        ),
        Case(name: "quoted fragment with space", svg: ##"<svg><rect fill='url("#a b")'/></svg>"##),
        Case(name: "quoted fragment with newline", svg: "<svg><rect fill='url(\"#a\nb\")'/></svg>"),
        Case(name: "quoted fragment with open paren", svg: ##"<svg><rect fill='url("#a(b")'/></svg>"##),
        Case(name: "quoted fragment with close paren", svg: ##"<svg><rect fill='url("#a)b")'/></svg>"##),
        Case(name: "quoted empty fragment", svg: ##"<svg><rect fill='url("#")'/></svg>"##),
        Case(name: "unquoted fragment with space", svg: "<svg><rect fill=\"url(#a b)\"/></svg>"),
        Case(name: "unquoted fragment with semicolon", svg: "<svg><rect fill=\"url(#a;b)\"/></svg>"),
        Case(name: "unquoted fragment with comment", svg: "<svg><rect fill=\"url(#a/**/)\"/></svg>"),

        // Entities & control characters
        Case(name: "bare ampersand in text", svg: "<svg><text>A & B</text></svg>"),
        Case(name: "bare ampersand in attribute", svg: "<svg id=\"a&b\"></svg>"),
        Case(name: "unknown named entity", svg: "<svg><text>&copy;</text></svg>"),
        Case(name: "unterminated entity", svg: "<svg><text>&amp</text></svg>"),
        Case(name: "NUL entity", svg: "<svg><text>&#0;</text></svg>"),
        Case(name: "control char entity", svg: "<svg><text>&#1;</text></svg>"),
        Case(name: "DEL entity", svg: "<svg><text>&#x7f;</text></svg>"),
        Case(name: "surrogate entity", svg: "<svg><text>&#xD800;</text></svg>"),
        Case(name: "overflow numeric entity", svg: "<svg><text>&#99999999;</text></svg>"),
        Case(name: "empty numeric entity", svg: "<svg><text>&#;</text></svg>"),
        Case(name: "empty hex entity", svg: "<svg><text>&#x;</text></svg>"),
        Case(name: "raw NUL byte", svg: "<svg>\u{0000}</svg>"),
        Case(name: "raw BEL control byte", svg: "<svg>\u{0007}</svg>"),
        Case(name: "raw form feed control byte", svg: "<svg>\u{000C}</svg>"),
        Case(name: "raw DEL byte", svg: "<svg>\u{007F}</svg>"),
    ]

    @Test(arguments: MermaidSVGGateTests.acceptedCases)
    func acceptsValidSVG(_ testCase: Case) {
        #expect(MermaidSVGGate.accepts(testCase.svg), "\(testCase.name) should be accepted")
    }

    @Test(arguments: MermaidSVGGateTests.rejectedCases)
    func rejectsUnsafeOrMalformedSVG(_ testCase: Case) {
        #expect(!MermaidSVGGate.accepts(testCase.svg), "\(testCase.name) should be rejected")
    }
}
