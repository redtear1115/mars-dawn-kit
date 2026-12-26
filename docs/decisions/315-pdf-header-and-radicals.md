# PDF export: repeated table headers and radicals next to their ideographs (#315)

## Table headers

WebKit printing on macOS does not repeat `<thead>` and ignores forced breaks on `tr` and
`tbody`. A forced break on a `table` is honored.

Decision: when saving to a file, split a long table into one table per page, each with a copy
of `thead` and the original column widths (`TableHeaderRepeat.swift`). Where to split comes
from two sources, each the one that knows:

- row heights and WebKit's shrink of a wide page: the DOM, laid out with print's media rules
  (`mediaType = "print"`) at the width WebKit prints at;
- where on its page each table starts: a probe print with invisible markers, read back from
  the PDF.

All tables are planned from one probe. A table below one that changed is planned from where the
change should leave it: the DOM gives every line and uncuttable box up to the next table (a
block's first and last lines kept together as its `orphans` and `widows` ask), and they are laid
onto pages one by one. The next probe corrects what that misses. A fragment that still runs over
lowers that table's page height to just under the fragment's. A split table is not kept whole
(`break-inside: auto`): WebKit would move a fragment that runs a little over to a new page, and
the probe could no longer see where it had been planned to start.

The markers take no room and their text runs leftwards (`direction: rtl`). Running rightwards,
the marker in a row's last cell stuck out past the page, the probe was laid out wider than the
print, and its breaks could leave a blank page in the real one.

Why this replaced the first version, which planned from screen heights and changed one break per
probe: print-only rules (a link's address) made rows taller than measured (blank pages), one
change at a time left fragments of one row behind, a wide page shrinks up to 2x and not the
assumed 1.25x (a third of each page empty), and the 40-probe limit ran out on many tables
(headers silently missing, export 50 times slower).

Cost: each probe prints the whole document. Measured on a Mac mini (macOS 27):

- 54 exports (9 documents of 10 to 90 tables, 3 layouts, A4 and Letter, up to 891 pages): 2 to
  7 probes.
- 45 tables with 45, 55 or 70 one-line paragraphs between them (169 to 219 pages): 2 or 3 probes,
  2.2 to 2.8 s. Without repeated headers one of these takes about 0.6 s.
- Not flat everywhere: each start the DOM measurement misses costs a probe. With several pages of
  wrapped paragraphs between tables on A4, 20, 40 and 80 tables took 9, 17 and 24 probes (Letter:
  5, 8, 8). The limit is 40, so far more tables of that kind could still reach it.

A page may hold a row fewer than it could.

Left alone: tables with `tfoot`, `colspan`, `rowspan`, no `thead`, or nested tables; a row taller
than a page continues without a header; a table short enough for one page is moved whole where
the layout keeps tables whole, as before, even if that leaves the text above it behind; the
print panel.

Rejected: CSS only (no effect); planning from the DOM alone (WebKit's page positions can't be
read from it); planning from the probe alone (every change needs another print to see).

## Radicals

CJK fonts draw a Kangxi radical and its ideograph with one glyph (⾔ U+2F94 and 言 U+8A00),
and a font's ToUnicode CMap holds one value per glyph, so one font cannot give both.

Decision: when a page writes a radical and also shows its ideograph, draw the radical in
Heiti SC (`RadicalIsolation.swift`). Only that font's CMap keeps the radical; the other fonts
map the glyph to the ideograph.

Cost: those radicals look slightly different. Documents without both are unchanged.

Rejected: keeping radicals file-wide (the previous behaviour, which copies 言 as ⾔);
rewriting text runs per occurrence inside the PDF content streams (much larger change).
