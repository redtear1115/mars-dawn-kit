# Document snapshots (#806)

Decision: build the preview, statistics, outline and math extraction in one parsing worker slot.
A session on that worker indexes guarded parse results by exact UTF-8 bytes and matches parse limits.
It also shares math extractions and footnote scans so consumers can reuse the work that produced
their input. The session ends on the worker and the snapshot carries only the resulting values.

The consumers still see the sources and limits they use independently. The renderer can reuse the
math extractor's rewritten-body check when it receives the same source. In footnote documents, the
outline uses the original body with definitions, the renderer removes definitions and inserts reference
placeholders, and statistics removes definitions and reference markers. These body parses stay separate
because their sources differ. The math check also keeps its own parse when footnote extraction changes
the checked source before rendering. The renderer scans for footnotes after math extraction, while
statistics scans the original body, so those scans stay separate when math rewrites the source.

The renderer and statistics share note parses when the note text and limits match, including repeated
note text. A note whose math was replaced by placeholders for rendering has different source bytes
from the note parsed for statistics, so it needs a separate parse. Per-expression TeX and escape
stand-in parses remain scoped to their individual calls.

Rejected: storing the Markdown tree in the snapshot would let it outlive the worker stack.
Giving every consumer one tree would lose the distinction between raw and rewritten source.
A cache shared across snapshots would retain trees past the document version that needs them.
