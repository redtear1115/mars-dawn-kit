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
        "<p>line<br>break<img src=\"x\" alt=\"a > b\"></p>",
        "<area><br><hr><img><input><source><track><wbr>",
        "<table><colgroup><col></colgroup></table>",
        "<br/><hr /><img src=\"x\" />",
        "<a title=\"x > y\" data-x='1 < 2' disabled href=https://example.com/>link</a>",
        "<a b=>ok</a>",
        "<!-- comment with <div> -->",
        "<!--><!---><p>ok</p>",
        "<!-- weird end --!><p>ok</p>",
        "<div class=\"html-block\"><details><summary>S</summary><p>body</p></details></div>",
        "<table><thead><tr><th>a</th></tr></thead><tbody><tr><td>x</td></tr></tbody></table>",
        "<table>\n<!-- comment -->\n<caption>Cap</caption>\n<colgroup><col><col></colgroup>\n<thead><tr><th>H</th></tr></thead>\n"
            + "<tbody><tr><td>B</td></tr></tbody>\n<tfoot><tr><td>F</td></tr></tfoot>\n</table>",
        "<dl><dt>term</dt><dd>definition</dd></dl>",
        "<ruby>漢<rp>(</rp><rt>かん</rt><rp>)</rp></ruby>",
        "<md-content-lang data-lang=\"ja\"></md-content-lang>",
        "<x-md-iframe src=\"x\"></x-md-iframe><x-md-link></x-md-link>",
        "<p \u{0}line=\"0\">a placeholder inside a tag</p>",
        // Renderer's table output (`HTMLVisitor.visitTable`).
        "<table \u{0}line=\"0\">\n<thead>\n<tr \u{0}line=\"0\"><th style=\"text-align:left\">a</th>"
            + "<th style=\"text-align:right\">b</th></tr>\n</thead>\n<tbody>\n"
            + "<tr \u{0}line=\"2\"><td style=\"text-align:left\">1</td>"
            + "<td style=\"text-align:right\">2</td></tr>\n</tbody>\n</table>\n",
        // Renderer's front matter table (`MarkdownRenderer.frontMatterHTML`).
        "<details class=\"front-matter\" \u{0}line=\"0\"><summary>Document info</summary>"
            + "<table><tbody><tr><th>title</th><td>Doc</td></tr></tbody></table></details>\n",
        // Renderer's task list (`HTMLVisitor.visitUnorderedList` + `visitListItem`).
        "<ul class=\"contains-task-list\" \u{0}line=\"0\">\n"
            + "<li class=\"task-list-item\" \u{0}line=\"0\"><input type=\"checkbox\" disabled checked> done\n</li>\n"
            + "<li class=\"task-list-item\" \u{0}line=\"1\"><input type=\"checkbox\" disabled> todo\n</li>\n</ul>\n",
        // Renderer's footnotes (`MarkdownRenderer.footnotesHTML`).
        "<section class=\"footnotes\">\n<ol>\n<li id=\"fn:1\"><p>Note. "
            + "<a href=\"#fnref:1\" class=\"footnote-backref\" aria-label=\"Back to reference 1\">\u{21A9}</a></p>\n</li>\n"
            + "</ol>\n<ul class=\"footnotes-unreferenced\">\n<li><p>Extra.</p>\n</li>\n</ul>\n</section>\n",
    ]

    static let unbalancedCases: [String] = [
        "<div>",
        "<div><span></span>",
        "</div>",
        "<div><span></div></span>",
        "</br>",
        "<br></br>",
        "<div/>",
        // Previously allowed under deny-list, now rejected by the strict allow-list.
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
        "<svg><title>name</title><foreignObject><x></x></foreignObject></svg>",
        "<svg/>",
        "<svg><path d=\"M0 0\"></svg>",
        "<svg><path d=M0/></svg>",
        // Specific review repro cases.
        "x <form><table><form></form></table></form> y",
        "<svg><font color=\"red\"></font><style/></svg>",
        "<svg><title><style><!--</style><div>--></style></title></svg>",
        "<div><svg><font color=\"red\"></font><a/></svg></div>",
        // Other disallowed / unknown elements.
        "<form><input></form>",
        "<button>ok</button>",
        "<select></select>",
        "<object></object>",
        "<marquee>hi</marquee>",
        "<base><embed><link><meta><keygen><param>",
        "<custom-widget></custom-widget>",
        // Unterminated constructs and syntax errors.
        "<!-- unterminated comment",
        "<!-- almost --",
        "<div",
        "<div class=\"unterminated>",
        "<div class='unterminated></div>",
        "<div a=",
        // Only comments are accepted after `<!`; WebKit drops a short declaration at the end
        // of a fragment but not when more follows.
        "<!d>",
        "<!do>",
        "<b>x</b><!dt>",
        "<?d =x><!x>x<!dt>",
        "<!x>",
        "<!DOCTYPE html><div>ok</div>",
        "<?xml version=\"1.0\"?><div>ok</div>",
        "<p>x</p>\r",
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
        // Rule 4: elements that close an open `<p>`.
        "<p><div>x</div></p>",
        "<p><span><div>x</div></span></p>",
        "<p><p>x</p></p>",
        "<p>line<br>break<hr><img src=\"x\" alt=\"a > b\"></p>",
        "<p><table><tbody><tr><td>x</td></tr></tbody></table></p>",
        // Rule 4: heading inside open heading.
        "<h1><h2>x</h2></h1>",
        "<h2><span><h3>x</h3></span></h2>",
        // Rule 4: `a` inside open `a`.
        "<a><a>x</a></a>",
        "<a href=\"x\"><span><a href=\"y\">z</a></span></a>",
        // Rule 4: `li`, `dt`/`dd`, `rt`/`rp` parent restrictions.
        "<li>x</li>",
        "<div><li>x</li></div>",
        "<ul><li><li>x</li></li></ul>",
        "<dt>x</dt>",
        "<div><dd>x</dd></div>",
        "<dl><dt><dd>x</dd></dt></dl>",
        "<rt>x</rt>",
        "<ruby><span><rp>(</rp></span></ruby>",
        // Rule 4: table structure parent and child restrictions.
        "<caption>x</caption>",
        "<div><tbody></tbody></div>",
        "<tr><td>x</td></tr>",
        "<col>",
        "<col>x<td></td>",
        "<table><tr><td>x</td></tr></table>",
        "<table><tbody><td>x</td></tbody></table>",
        "<table><col></table>",
        "<table><tbody><tr><col></tr></tbody></table>",
        "<table><caption><thead></thead></caption></table>",
        // Rule 4: disallowed start tags and non-whitespace text inside table structure.
        "<table><div>x</div></table>",
        "<table>text</table>",
        "<table>&nbsp;</table>",
        "<table>< </table>",
        "<table><thead>text</thead></table>",
        "<table><tbody><div></div></tbody></table>",
        "<table><tfoot>&amp;</tfoot></table>",
        "<table><tbody><tr>text</tr></tbody></table>",
        "<table><tbody><tr><div></div></tr></tbody></table>",
        "<table><colgroup>text</colgroup></table>",
        "<table><colgroup><div></div></colgroup></table>",
        // Disallowed template and foreign breakout cases.
        "<template><p>x</p></template>",
        "<svg><div></div></svg>",
        "<svg><foreignObject><x/></foreignObject></svg>",
        // A later block's line placeholder would end up in text, a comment or a value.
        "<textarea><p \u{0}line=\"0\">x</p></textarea>",
        "<!-- <p \u{0}line=\"0\">x</p> -->",
        "<div title='<p \u{0}line=0>'></div>",
        "<div title=<p \u{0}line=\"0\">x</div>",
        "<div title=a\u{0}b></div>",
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
