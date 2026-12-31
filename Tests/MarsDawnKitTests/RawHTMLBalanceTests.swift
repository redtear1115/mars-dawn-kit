import Testing
@testable import MarsDawnKit

@Suite("RawHTMLBalance")
struct RawHTMLBalanceTests {
    static let balancedCases: [String] = [
        "",
        "plain text without tags",
        "1 < 2 and 3 > 1 and a <3 b and x<=y and trailing <",
        "<p>Hello</p>",
        "<DIV class=\"a\"><span>text</span></div >",
        "<p>line<br>break<hr><img src=\"x\" alt=\"a > b\"></p>",
        "<area><base><br><embed><hr><img><input><link><meta><source><track><wbr><keygen><param>",
        "<br/><hr /><img src=\"x\" />",
        "<a title=\"x > y\" data-x='1 < 2' disabled href=https://example.com/>link</a>",
        "<a b=>ok</a>",
        "<!-- comment with <div> -->",
        "<!--><!---><p>ok</p>",
        "<!-- weird end --!><p>ok</p>",
        "<!DOCTYPE html><div>ok</div>",
        "<?xml version=\"1.0\"?><div>ok</div>",
        "<svg><path d=\"M0 0\"/><g><rect width=\"1\" height=\"1\" /></g></svg>",
        "<math><mrow><mi>x</mi><mspace width=\"1em\"/></mrow></math>",
        "<script>if (a < b) { var s = '<div>'; }</script>",
        "<script>var x = 1;</script><!-- comment after -->",
        "<style>div > p { content: '<div>'; } <!-- ok in style --></style>",
        "<textarea><div>unclosed</textarea>",
        "<title>a < b & <b></title>",
        "<xmp><div></xmp>",
        "<noembed><div></noembed>",
        "<noframes><div></noframes>",
        "<noscript><div></noscript>",
        "<iframe srcdoc=\"<div>\">fallback <div></iframe>",
        "<div class=\"html-block\"><details><summary>S</summary><p>body</p></details></div>",
        "<table><thead><tr><th>a</th></tr></thead><tbody><tr><td>x</td></tr></tbody></table>",
        "<svg><title>name</title><foreignObject><x></x></foreignObject></svg>",
        "<p \u{0}line=\"0\">a placeholder inside a tag</p>",
    ]

    static let unbalancedCases: [String] = [
        "<div>",
        "<div><span></span>",
        "</div>",
        "<div><span></div></span>",
        "</br>",
        "<br></br>",
        "<div/>",
        "<svg/>",
        "<svg><path d=\"M0 0\"></svg>",
        "<svg><path d=M0/></svg>",
        "<!-- unterminated comment",
        "<!-- almost --",
        "<div",
        "<div class=\"unterminated>",
        "<div class='unterminated></div>",
        "<div a=",
        "<![CDATA[foo]]>",
        "<![cdata[foo]]>",
        "<plaintext>anything",
        "<PLAINTEXT>anything</plaintext>",
        "<script>var x = 1;",
        "<script>var x = 1;</script",
        "<script><!-- var x = 1; --></script>",
        "<script><!-- </script>",
        "<script/>",
        "<style>body {",
        "<textarea>unclosed",
        "<title>unclosed",
        "<xmp>unclosed",
        "<noembed>unclosed",
        "<noframes>unclosed",
        "<noscript>unclosed",
        "<iframe>unclosed",
        "<!DOCTYPE html",
        "<?xml version=\"1.0\"",
        "<div></></div>",
        "<div></123></div>",
        "<div class=\"html-block\"><div>\n</div>\n",
        "<div class=\"html-block\"></div>\n</div>\n",
        // Parsed by context, so a block on its own would not parse as it does in the page.
        "<tr><td>x</td></tr>",
        "<col>",
        "<col>x<td></td>",
        "<template><p>x</p></template>",
        "<svg><div></div></svg>",
        "<svg><foreignObject><x/></foreignObject></svg>",
        // A later block's line placeholder would end up in text, a comment or a value.
        "<textarea><p \u{0}line=\"0\">x</p></textarea>",
        "<!-- <p \u{0}line=\"0\">x</p> -->",
        "<div title='<p \u{0}line=0>'></div>",
        "<div title=<p \u{0}line=\"0\">x</div>",
    ]

    @Test("Balanced fragments return true", arguments: balancedCases)
    func balancedInputs(_ html: String) {
        #expect(RawHTMLBalance.isSelfContained(html), "expected balanced: \(html)")
    }

    @Test("Unbalanced fragments return false", arguments: unbalancedCases)
    func unbalancedInputs(_ html: String) {
        #expect(!RawHTMLBalance.isSelfContained(html), "expected unbalanced: \(html)")
    }
}
