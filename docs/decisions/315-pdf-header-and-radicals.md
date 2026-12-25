# PDF export: repeated table headers and radicals next to their ideographs (#315)

## Table headers

WebKit printing on macOS does not repeat `<thead>` and ignores forced breaks on `tr` and
`tbody`. A forced break on a `table` is honored.

Decision: when saving to a file, print the page once to find where each row lands, then split
a table that crosses pages into one table per page, each with a copy of `thead` and the
original column widths (`TableHeaderRepeat.swift`). Pagination is read back from the probe
PDF, not computed from element heights.

Cost: one extra print for a document with an eligible table, plus one per table that crosses
pages. A page may hold slightly fewer rows than without the split.

Left alone: tables with `tfoot`, `colspan`, `rowspan`, no `thead`, or nested tables; a single
row taller than a page; the print panel.

Rejected: CSS only (no effect); estimating page positions from the DOM (WebKit paginates
line by line, so the estimate is wrong near a page foot).

## Radicals

CJK fonts draw a Kangxi radical and its ideograph with one glyph (⾔ U+2F94 and 言 U+8A00),
and a font's ToUnicode CMap holds one value per glyph, so one font cannot give both.

Decision: when a page writes a radical and also shows its ideograph, draw the radical in
Heiti SC (`RadicalIsolation.swift`). Only that font's CMap keeps the radical; the other fonts
map the glyph to the ideograph.

Cost: those radicals look slightly different. Documents without both are unchanged.

Rejected: keeping radicals file-wide (the previous behaviour, which copies 言 as ⾔);
rewriting text runs per occurrence inside the PDF content streams (much larger change).
