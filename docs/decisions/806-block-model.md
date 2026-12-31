# Block model and preview patches (#806 S1)

Decision: add a block mode beside the whole-document renderer. `BlockModel` is a pure value: the
document's top-level blocks, each with an ID, a content hash, a start line, a kind and its HTML.
The page applies the difference between two models through `MarsDawn.updateBlocks`. The existing
`MarkdownRenderer.render` and `PreviewWebView.updateScript` keep their signatures and output.

Block mode still parses and renders the whole document for every version. What it saves is on the
page: unchanged blocks keep their DOM nodes, and only new blocks are sent. Rendering one block on
its own was rejected because reference links, footnotes, heading slugs and the table of contents
make a block's HTML depend on the rest of the document.

## Lines

A block's stored HTML holds each source line relative to the block's first line, and the block holds
that first line. Inserting a line above therefore changes `startLine` only: the HTML, hash and ID stay
the same and the patch moves the existing nodes' `data-line`.

When an edit changes only relative line numbers inside a block (for example adding a blank line inside
a `<details>` block or a foldable callout), the block's template and hash differ, so the block is sent
again. The page pools the dropped block's nodes by their markup without `data-line`, reuses the
existing elements (so open `<details>` blocks and folds stay), and only moves their `data-line`.

The stored form is ` <U+0000>line="R"`. Text markers were rejected because a document can spell any
printable string (through entities or backslash escapes), and rewriting `data-line` in finished HTML
would also move the `data-line` of the document's own raw HTML. The parser turns `&#0;` into U+FFFD,
so U+0000 can only come from a source that holds the byte, and such a source takes the full update.
`Block.html` expands the placeholders, and the blocks joined together equal
`MarkdownRenderer.render` byte for byte.

## IDs

Blocks with the same HTML are matched to the previous model in order. A block edited in place keeps
its ID when the block before it matched and the kinds are the same. Every other block gets a new ID.
IDs are stable only along a chain of `previous:` values.

## App integration

Keep the last model the page accepted.

```swift
guard let model = await BlockModel.make(markdown: text, options: options, previous: applied) else { return }
let script = PreviewWebView.blockUpdateScript(model: model, previous: applied)
// Evaluate `script`. It returns true when the page took the update.
// On false, evaluate PreviewWebView.blockUpdateScript(model: model, previous: nil).
applied = model   // only after true
```

- The page returns `false` when it does not hold `previous`, for example after a reload or after
  `updateScript`. A patch with `previous: nil` holds every block and still reuses the ones already on
  the page.
- When `model.fullUpdateReason` is set, the script sends the whole document through `update()` by
  itself. The reasons are markup outside the block-balance allow-list, and U+0000 in the source.
  The balance check is a strict allow-list: the block patch is used only when every block's HTML is
  made of markup the check knows to be self-contained. Anything else — `svg`, `math`, `noscript`,
  `form`, `script`, `style`, unknown elements, implied closes, irregular tables, unclosed tags, or
  `<!` and `<?` markup other than a comment — takes the whole-document update.
- `DocumentSnapshot(markdown:options:previousBlocks:)` renders once and returns both `blockModel` and
  `renderResult`. The initializer without `previousBlocks` leaves `blockModel` nil.

To roll back, call `updateScript(html:lineCount:)` as before. There is no setting or stored state to
undo, and the two can be mixed on one page.

## Rejected

Changing `updateScript` to patch by itself would leave the App no way back without a new kit release.
Diffing HTML in the page would still send the whole document on each keystroke, and inserting a line
would still change every later block.
