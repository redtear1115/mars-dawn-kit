#if os(macOS)
import AppKit
import PDFKit
import WebKit

/// Repeats a long table's header at the top of every page it continues onto (mars-dawn-kit#315).
///
/// WebKit prints `thead` once: `display: table-header-group` does not repeat it, and a forced
/// break on a row or row group is ignored. So the table is split into one table per page, each
/// with a copy of the header, and each after the first breaks before.
///
/// Two things are needed to place the breaks, and each comes from where WebKit can tell it:
/// - how tall every row prints and how much WebKit shrinks the page: the DOM, laid out with
///   print's media rules at the width WebKit prints at (`measureScript`);
/// - where on its page each table starts: a probe print, with an invisible marker at the end
///   of every cell, found again with PDFKit.
///
/// Every table is planned from one probe (`plan`): a table after one that changed is planned from
/// where the change should leave it, and the next probe corrects what was wrong. Each probe
/// settles at least the first table that was not yet right. Column widths are the unsplit
/// table's, held by a zero-height row of that width per table.
///
/// Only a job that saves straight to a file gets this: a print panel can change the paper, and
/// breaks placed for one paper are wrong on another.
///
/// Left as they are: a table with no `thead`, a nested one, one with a `tfoot` or with a cell
/// spanning rows or columns.
enum TableHeaderRepeat {
    /// A bound on the probe prints. It is met only if the plans never settle; every table then
    /// keeps the split planned last, with its headers.
    static let maxProbes = 40
    /// Kept free at the foot of a planned page, CSS px, for rounding.
    static let slack = 6.0
    /// How far below its place a table's top reads back from a probe, CSS px (the marker's box
    /// against its glyphs'). Predicted starts are shifted by it, so they agree with read ones
    /// and a row at the foot of a page isn't planned one way and then the other.
    static let readBack = 2.0
    /// WebKit's largest shrink of a page whose content is wider than it (its smallest is
    /// `HandoutLayout.printLayoutScale`).
    static let maxShrink = 2.0

    /// What `measureScript` read of one table, CSS px.
    struct Table: Equatable {
        /// The header row's height, and each body row's.
        var header: Double
        var rows: [Double]
        /// From the table's top to the header's marker.
        var marker: Double
        /// From the top of the headings right above the table to the table's.
        var lead: Double
        /// From the table's bottom to the next table's top (0 for the last one).
        var gap: Double
        /// The top and bottom of every line, or box that can't be cut, in that gap, from this
        /// table's bottom.
        var between: [Line]
        /// Whether a forced break lies in that gap, so this table doesn't move the next.
        var gapBreaks: Bool
        /// Whether the page's CSS keeps the table whole (`break-inside: avoid`).
        var keptWhole: Bool
        /// The table's bottom margin. WebKit counts it when it decides a table it keeps whole
        /// fits.
        var margin: Double
    }

    /// A part of the page that goes to one page whole.
    struct Line: Equatable {
        var top: Double
        var bottom: Double
    }

    /// Where the table after `table` should start on its page, when `table` ends `end` down
    /// its own. What lies between goes over pages line by line, as it prints: a line that
    /// doesn't fit starts a page, and what was left under it stays empty. (A position taken
    /// as if the content could be cut anywhere is off by that much per page, and each table
    /// after it would need a probe of its own.)
    static func follow(_ table: Table, end: Double, page: Double) -> Double {
        var shift = end
        for line in table.between where shift + line.bottom > page && shift + line.top > 0 {
            shift = -line.top
        }
        let next = shift + table.gap
        // Margins don't carry over to a new page.
        return next < page ? max(0, next) : 0
    }

    /// Where one table breaks.
    struct Plan: Equatable {
        /// Whether the table (with its headings) starts a new page.
        var newPage = false
        /// The first body row of each page after its first.
        var cuts: [Int] = []
    }

    /// Splits `table`, whose top is `start` below the top of its page, into pages `capacity`
    /// tall. `end` is how far down its last page it reaches. `mayMove` is false while something
    /// above the table has shifted since the probe: a table moved to a new page is never seen
    /// where it would fall again, so that is only decided from a `start` that still holds. Until
    /// then it is split as it would be on the new page, so what is below is planned from about
    /// where it will be.
    static func plan(_ table: Table, start: Double, capacity: Double, mayMove: Bool = true) -> (plan: Plan, end: Double) {
        let whole = table.keptWhole ? capacity - table.margin : capacity
        let total = table.header + table.rows.reduce(0, +)
        if start + total <= whole { return (Plan(), start + total) }
        // WebKit moves a table it keeps whole to a new page by itself.
        if table.keptWhole && total <= whole { return (Plan(), total) }
        var result = Plan()
        var used = start + table.header
        // The header never stays alone at the foot of a page.
        if let first = table.rows.first, used + first > capacity, table.lead + table.header + first <= capacity {
            result.newPage = mayMove
            used = table.lead + table.header
        }
        var onPage = 0
        for (index, height) in table.rows.enumerated() {
            // At least one row a page, however tall.
            if onPage > 0 && used + height > capacity {
                result.cuts.append(index)
                used = table.header
                onPage = 0
            }
            used += height
            onPage += 1
        }
        return (result, used)
    }

    /// Plans every table from one probe. `starts` is each table's top on its page as the last
    /// plan took it, `plans` what the probed page was split by; both are updated. `markers`
    /// finds the printed markers; `scale` turns their points into CSS px, and `topMargin` is the
    /// page's, in points. Returns whether any plan changed.
    static func replan(
        _ tables: [Table], markers: [String: Marker], scale: Double, topMargin: Double, capacity: Double,
        plans: inout [Plan], starts: inout [Double?], ends: inout [Double?], shaved: inout [Double]
    ) -> Bool {
        var changed = false
        // Whether something above has moved what follows from where the probe printed it.
        var shifted = false
        var predicted: Double?
        for (index, table) in tables.enumerated() {
            guard let header = markers["T\(index)H0"] else { predicted = nil; continue }
            let observed = (header.top - topMargin) * scale - table.marker
            // The page was split for this start, and a fragment still ran over: the table prints a
            // little taller than measured, so its pages get just less than that fragment's height.
            let expected = plans[index].newPage ? table.lead : starts[index]
            if let expected, abs(observed - expected) < 3, let over = overflow(table: index, plan: plans[index], rows: table.rows.count, markers: markers) {
                let height = (over.lowerBound == 0 ? expected : 0) + table.header + table.rows[over].reduce(0, +)
                shaved[index] = max(shaved[index], capacity - height + 1)
            }
            // A table the probed page moved to a new page is seen there, not where it would fall:
            // it keeps its start while nothing above it changes, and is looked at again if
            // something does.
            let start = predicted ?? (plans[index].newPage && !shifted ? starts[index] ?? observed : observed)
            var (plan, end) = plan(table, start: start, capacity: capacity - shaved[index], mayMove: !shifted)
            // A row that fits its page only to within a few pixels is left on the next one if it
            // was planned there: the split still prints right, and changing it would cost a
            // probe, and another when the next start reads a pixel differently.
            let old = plans[index]
            if !plan.newPage, !old.newPage, let first = old.cuts.first,
               plan.cuts.first == first + 1, let last = old.cuts.last,
               start + table.header + table.rows[...first].reduce(0, +) > capacity - shaved[index] - 2 * readBack {
                plan = old
                end = table.header + table.rows[last...].reduce(0, +)
            }
            let moved = plan != plans[index] || (predicted != nil && abs(start - observed) > 1)
            if plan != plans[index] {
                changed = true
                // Another split that ends where the last one did leaves what follows in place.
                if !table.gapBreaks && ends[index].map({ abs($0 - end) > 1 }) ?? true { shifted = true }
            }
            ends[index] = end
            plans[index] = plan
            starts[index] = start
            predicted = nil
            if moved && !table.gapBreaks {
                // The text between isn't split by us, so it takes the page nearly to its foot: of
                // `slack`, only what a printed table runs over its rows is left out.
                predicted = follow(table, end: end, page: capacity + slack / 2) + readBack
            }
        }
        return changed
    }

    /// The rows of the first fragment of table `index` that didn't all print on its header's
    /// page, or that pushed a blank page before the next fragment.
    static func overflow(table index: Int, plan: Plan, rows: Int, markers: [String: Marker]) -> Range<Int>? {
        let bounds = [0] + plan.cuts + [rows]
        for fragment in 0..<(bounds.count - 1) {
            let range = bounds[fragment]..<bounds[fragment + 1]
            guard range.count > 1, let header = markers["T\(index)H\(fragment)"] else { continue }
            let pages = range.compactMap { markers["T\(index)R\($0)"]?.page }
            guard let last = pages.last else { continue }
            let next = markers["T\(index)H\(fragment + 1)"]?.page
            if pages.contains(where: { $0 != header.page }) || (next.map { $0 - last > 1 } ?? false) { return range }
        }
        return nil
    }

    /// Marks the rows of every table that could be split, and returns how many tables there are.
    static let markScript = """
    const content = document.getElementById("content");
    if (!content) return 0;
    const eligible = [...content.querySelectorAll("table")].filter((table) =>
      table.tHead && table.tHead.rows.length > 0 && !table.tFoot
      && table.rows.length > table.tHead.rows.length
      && !table.parentElement.closest("table") && !table.querySelector("table")
      && !table.closest(".front-matter")
      && [...table.rows].every((row) => [...row.cells].every((cell) => cell.colSpan === 1 && cell.rowSpan === 1))
      && table.getClientRects().length > 0);
    if (!eligible.length) return 0;
    const style = document.createElement("style");
    // A marker takes no room, and its text runs to the left of it (`direction: rtl`): running
    // to the right, the one at the end of a row's last cell stuck out past the page, the probe
    // was laid out wider than the print, and its breaks left a blank page in the real one.
    style.textContent = "." + token + "-row { display: inline-block; width: 0; height: 0; overflow: visible; vertical-align: top;"
      + " color: transparent; font-size: 1px; line-height: 1px; white-space: nowrap; direction: rtl; }";
    document.head.append(style);
    const state = { style: style, marks: [], tables: [] };
    globalThis.marsDawnTables = state;
    // At the end of every cell: a row the page cuts through can leave its box at the foot of
    // one page and its text on the next, so a row is where the last of its text is.
    const mark = (row, key) => {
      for (const cell of row.cells) {
        const span = document.createElement("span");
        span.className = token + "-row";
        span.textContent = token + key + "Z";
        // Inside the cell's last block, if it ends with one: after it, the marker would get a
        // line of its own, and the probe would lay the table out taller than the print.
        let end = cell;
        while (end.lastElementChild && !getComputedStyle(end.lastElementChild).display.startsWith("inline")) {
          end = end.lastElementChild;
        }
        end.append(span);
        state.marks.push(span);
      }
    };
    eligible.forEach((table, t) => {
      const rows = [...table.rows].slice(table.tHead.rows.length);
      rows.forEach((row, r) => mark(row, "T" + t + "R" + r));
      state.tables.push({
        table: table,
        rows: rows.map((row) => ({ row: row, body: row.parentElement })),
        keys: rows.map((row, r) => "T" + t + "R" + r),
        copies: [],
        broken: null,
        sizer: null,
      });
      mark(table.tHead.rows[0], "T" + t + "H0");
    });
    return eligible.length;
    """

    /// Reads how every marked table prints. Run it with the page's media set to `print`: the
    /// page is laid out as wide as WebKit prints it, `HandoutLayout.printLayoutScale` times the
    /// printable width, or as much wider as the content needs, up to `maxShrink` times.
    static let measureScript = """
    const state = globalThis.marsDawnTables;
    if (!state) return null;
    const sheet = document.createElement("style");
    const widthOf = (scale) => "html { width: " + (printableWidth * scale) + "px; }"
      + " .markdown-body, [data-theme] .markdown-body { max-width: none; }";
    sheet.textContent = widthOf(minScale);
    document.head.append(sheet);
    try {
      let scale = minScale;
      const needed = document.documentElement.scrollWidth;
      if (needed > printableWidth * scale + 1) {
        scale = Math.min(maxScale, needed / printableWidth);
        sheet.textContent = widthOf(scale);
      }
      const rect = (el) => el.getBoundingClientRect();
      // The headings right above a table go to a new page with it.
      const lead = (table) => {
        let first = table;
        while (first.previousElementSibling && /^H[1-6]$/.test(first.previousElementSibling.tagName)) {
          first = first.previousElementSibling;
        }
        return rect(table).top - rect(first).top;
      };
      const breaks = [...document.querySelectorAll(".export-page-break, .export-h1-break")];
      const follows = (a, b) => (a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
      // What goes to one page whole between `table` and `next`: lines of text, with a block's
      // first and last ones together as its `orphans` and `widows` ask, and boxes that can't
      // be cut. Each is [top, bottom] from the table's bottom.
      const between = (table, next) => {
        const base = rect(table).bottom, boxes = [], blocks = new Map();
        const walker = document.createTreeWalker(document.getElementById("content"), NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
        const range = document.createRange();
        walker.currentNode = table;
        let node = walker.nextSibling();
        while (!node && walker.parentNode()) node = walker.nextSibling();
        while (node && node !== next && follows(node, next)) {
          let whole = false;
          if (node.nodeType === Node.ELEMENT_NODE) {
            whole = !node.contains(next) && (node.matches("img, svg, video, canvas, hr, tr, .katex-display")
              || getComputedStyle(node).breakInside === "avoid");
            if (whole) boxes.push(rect(node));
          } else if (node.textContent.trim()) {
            let block = node.parentElement;
            while (getComputedStyle(block).display.startsWith("inline")) block = block.parentElement;
            const height = parseFloat(getComputedStyle(node.parentElement).lineHeight) || 0;
            range.selectNodeContents(node);
            const lines = blocks.get(block) || [];
            for (const box of range.getClientRects()) {
              const half = Math.max(height, box.height) / 2, middle = (box.top + box.bottom) / 2;
              const line = lines.find((other) => middle > other.top && middle < other.bottom);
              if (line) {
                line.top = Math.min(line.top, middle - half);
                line.bottom = Math.max(line.bottom, middle + half);
              } else {
                lines.push({ top: middle - half, bottom: middle + half });
              }
            }
            if (lines.length) blocks.set(block, lines);
          }
          if (whole || !walker.firstChild()) {
            node = walker.nextSibling();
            while (!node && walker.parentNode()) node = walker.nextSibling();
          } else {
            node = walker.currentNode;
          }
        }
        for (const [block, lines] of blocks) {
          lines.sort((a, b) => a.top - b.top);
          const join = (from, count) => lines.splice(from, count,
            { top: lines[from].top, bottom: lines[from + count - 1].bottom });
          const css = getComputedStyle(block);
          const orphans = parseInt(css.orphans) || 2, widows = parseInt(css.widows) || 2;
          if (lines.length < orphans + widows) {
            join(0, lines.length);
          } else {
            join(lines.length - widows, widows);
            join(0, orphans);
          }
          boxes.push(...lines);
        }
        return boxes.map((box) => [box.top - base, box.bottom - base]).sort((a, b) => a[0] - b[0]);
      };
      const tables = state.tables.map((entry, t) => {
        const table = entry.table, next = state.tables[t + 1];
        const header = table.tHead.rows[0];
        entry.widths = [...header.cells].map((cell) => {
          const css = getComputedStyle(cell);
          const inner = rect(cell).width - parseFloat(css.paddingLeft) - parseFloat(css.paddingRight)
            - (parseFloat(css.borderLeftWidth) + parseFloat(css.borderRightWidth)) / (css.borderCollapse === "collapse" ? 2 : 1);
          return Math.max(0, Math.floor(inner * 100) / 100);
        });
        const markers = [...header.querySelectorAll("." + token + "-row")].map((span) => rect(span).top);
        return {
          header: rect(table.tHead).height,
          rows: entry.rows.map((item) => rect(item.row).height),
          marker: Math.min(...markers) - rect(table).top,
          lead: lead(table),
          gap: next ? Math.max(0, rect(next.table).top - rect(table).bottom) : 0,
          between: next ? between(table, next.table) : [],
          gapBreaks: !!next && breaks.some((el) => !table.contains(el) && follows(table, el)
            && (el === next.table || el.contains(next.table) || follows(el, next.table))),
          keptWhole: getComputedStyle(table).breakInside === "avoid",
          margin: parseFloat(getComputedStyle(table).marginBottom) || 0,
        };
      });
      return { scale: scale, tables: tables };
    } finally {
      sheet.remove();
    }
    """

    /// Puts every table back together, then splits each as `plans` say.
    static let applyScript = """
    const state = globalThis.marsDawnTables;
    if (!state) return false;
    const breakBefore = "export-page-break";
    // Holds the columns at `widths`: a row of no height whose cells are exactly that wide.
    const sizer = (widths) => {
      const row = document.createElement("tr");
      row.setAttribute("aria-hidden", "true");
      for (const width of widths) {
        const cell = document.createElement("td");
        cell.style.cssText = "padding-top:0;padding-bottom:0;border-top:0;border-bottom:0;height:0;line-height:0";
        const box = document.createElement("div");
        box.style.cssText = "height:0;width:" + width + "px";
        cell.append(box);
        row.append(cell);
      }
      return row;
    };
    for (const entry of state.tables) {
      for (const copy of entry.copies) copy.remove();
      entry.copies = [];
      for (const item of entry.rows) item.body.append(item.row);
      if (entry.sizer) entry.sizer.remove();
      entry.sizer = null;
      entry.table.style.removeProperty("break-inside");
      if (entry.broken) entry.broken.classList.remove(breakBefore);
      entry.broken = null;
    }
    state.tables.forEach((entry, t) => {
      const plan = plans[t], table = entry.table;
      if (plan.newPage) {
        let first = table;
        while (first.previousElementSibling && /^H[1-6]$/.test(first.previousElementSibling.tagName)) {
          first = first.previousElementSibling;
        }
        if (!first.classList.contains(breakBefore)) {
          first.classList.add(breakBefore);
          entry.broken = first;
        }
      }
      if (!plan.cuts.length) return;
      // A fragment is never kept whole: WebKit would move one that runs a little over to a new
      // page by itself, and the probe could no longer tell where it was planned to start.
      table.style.setProperty("break-inside", "auto");
      entry.sizer = sizer(entry.widths);
      table.tHead.append(entry.sizer);
      let last = table;
      plan.cuts.forEach((from, f) => {
        const to = f + 1 < plan.cuts.length ? plan.cuts[f + 1] : entry.rows.length;
        const copy = table.cloneNode(false);
        copy.removeAttribute("id");
        copy.classList.add(breakBefore);
        copy.style.marginTop = "0";
        for (const group of table.querySelectorAll(":scope > colgroup")) copy.append(group.cloneNode(true));
        const head = table.tHead.cloneNode(true);
        head.querySelectorAll("[id]").forEach((el) => el.removeAttribute("id"));
        for (const marker of head.querySelectorAll("." + token + "-row")) {
          marker.textContent = token + "T" + t + "H" + (f + 1) + "Z";
          state.marks.push(marker);
        }
        copy.append(head);
        let body = null, source = null;
        for (const item of entry.rows.slice(from, to)) {
          if (item.body !== source) {
            source = item.body;
            body = source.cloneNode(false);
            body.removeAttribute("id");
            copy.append(body);
          }
          body.append(item.row);
        }
        last.after(copy);
        last = copy;
        entry.copies.push(copy);
      });
    });
    return true;
    """

    static let unmarkScript = """
    const state = globalThis.marsDawnTables;
    if (!state) return false;
    for (const span of state.marks) span.remove();
    state.style.remove();
    delete globalThis.marsDawnTables;
    return true;
    """

    /// Where a marker printed: its page, and how far below the page's top, in points.
    struct Marker: Equatable {
        var page: Int
        var top: Double
    }

    /// Each marker in `document`. A key found on several pages counts on the last: a row's
    /// cells can end on different pages, and macOS 27.2 also prints what starts a new page at
    /// the foot of the page before (kit#250). On that page the highest one counts.
    static func markers(token: String, in document: PDFDocument) -> [String: Marker] {
        guard let regex = try? NSRegularExpression(pattern: token + #"(T\d+[RH]\d+)Z"#) else { return [:] }
        var result: [String: Marker] = [:]
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), let text = page.string else { continue }
            let height = page.bounds(for: .mediaBox).height
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                let key = String(text[range])
                // Only the headers' positions are read; finding every row's would cost more.
                let top = key.contains("H") ? page.selection(for: match.range).map { height - $0.bounds(for: page).maxY } : 0
                guard let top else { continue }
                if let found = result[key], found.page == index, found.top <= top { continue }
                result[key] = Marker(page: index, top: top)
            }
        }
        return result
    }
}

extension DocumentExporter {
    /// Splits the prepared page's long tables so every page of one starts with its header, for
    /// the job `configured` describes. Probe prints go to a private folder that is removed on
    /// every way out. Returns how many there were. See `TableHeaderRepeat`.
    ///
    /// `fixedToken` and `probed` are for tests: the markers' text, which is random otherwise,
    /// and every probe print.
    @discardableResult
    func repeatTableHeaders(
        configured: NSPrintOperation, host: NSWindow, fixedToken: String? = nil, probed: ((PDFDocument) -> Void)? = nil
    ) async throws -> Int {
        let token = fixedToken ?? "t" + ManualLayout.makeToken().lowercased().filter { $0.isLetter || $0.isNumber }
        let marked = try await webView.callAsyncJavaScript(
            TableHeaderRepeat.markScript, arguments: ["token": token], in: nil, contentWorld: ManualLayout.world
        ) as? Int ?? 0
        guard marked > 0 else { return 0 }

        let info = configured.printInfo
        let margins = layout.pageMargins
        // Measured as it prints: print's rules, such as link addresses, change the row heights.
        let media = webView.mediaType
        webView.mediaType = "print"
        let measured = try await webView.callAsyncJavaScript(
            TableHeaderRepeat.measureScript,
            arguments: [
                "token": token, "printableWidth": Double(layout.printableWidth(paperWidth: info.paperSize.width)),
                "minScale": HandoutLayout.printLayoutScale, "maxScale": TableHeaderRepeat.maxShrink,
            ],
            in: nil, contentWorld: ManualLayout.world
        ) as? [String: Any]
        webView.mediaType = media

        var probes = 0
        if let scale = (measured?["scale"] as? NSNumber)?.doubleValue, let raw = measured?["tables"] as? [[String: Any]] {
            let tables = raw.compactMap(TableHeaderRepeat.Table.init(script:))
            if tables.count == marked {
                let capacity = Double(info.paperSize.height - margins.top - margins.bottom) * scale - TableHeaderRepeat.slack
                probes = try await splitTables(
                    tables, token: token, scale: scale, capacity: capacity, configured: configured, host: host, probed: probed
                )
            }
        }
        _ = try await webView.callAsyncJavaScript(TableHeaderRepeat.unmarkScript, arguments: [:], in: nil, contentWorld: ManualLayout.world)
        return probes
    }

    /// Probes, plans and applies until no table's plan changes.
    private func splitTables(
        _ tables: [TableHeaderRepeat.Table], token: String, scale: Double, capacity: Double,
        configured: NSPrintOperation, host: NSWindow, probed: ((PDFDocument) -> Void)?
    ) async throws -> Int {
        let files = FileManager.default
        let work = files.temporaryDirectory.appendingPathComponent("marsdawn-tables-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: work) }

        var plans = [TableHeaderRepeat.Plan](repeating: .init(), count: tables.count)
        var starts = [Double?](repeating: nil, count: tables.count)
        var ends = [Double?](repeating: nil, count: tables.count)
        var shaved = [Double](repeating: 0, count: tables.count)
        var probes = 0
        while probes < TableHeaderRepeat.maxProbes {
            try Task.checkCancellation()
            let url = work.appendingPathComponent("probe-\(probes).pdf")
            // A probe that can't print leaves the tables as they are; the real print reports it.
            guard await printPass(like: configured, to: url, host: host), let document = PDFDocument(url: url) else { break }
            probes += 1
            probed?(document)
            let changed = TableHeaderRepeat.replan(
                tables, markers: TableHeaderRepeat.markers(token: token, in: document), scale: scale,
                topMargin: Double(configured.printInfo.topMargin), capacity: capacity,
                plans: &plans, starts: &starts, ends: &ends, shaved: &shaved
            )
            try? files.removeItem(at: url)
            guard changed else { break }
            _ = try await webView.callAsyncJavaScript(
                TableHeaderRepeat.applyScript,
                arguments: ["token": token, "plans": plans.map { ["newPage": $0.newPage, "cuts": $0.cuts] as [String: Any] }],
                in: nil, contentWorld: ManualLayout.world
            )
        }
        return probes
    }
}

extension TableHeaderRepeat.Table {
    /// One of `TableHeaderRepeat.measureScript`'s tables.
    init?(script: [String: Any]) {
        func number(_ key: String) -> Double? { (script[key] as? NSNumber)?.doubleValue }
        guard let header = number("header"), let rows = script["rows"] as? [NSNumber], let marker = number("marker"),
              let lead = number("lead"), let gap = number("gap"), let gapBreaks = script["gapBreaks"] as? Bool,
              let keptWhole = script["keptWhole"] as? Bool, let margin = number("margin"),
              let between = script["between"] as? [[NSNumber]] else { return nil }
        self.init(
            header: header, rows: rows.map(\.doubleValue), marker: marker, lead: lead, gap: gap,
            between: between.compactMap { $0.count == 2 ? TableHeaderRepeat.Line(top: $0[0].doubleValue, bottom: $0[1].doubleValue) : nil },
            gapBreaks: gapBreaks, keptWhole: keptWhole, margin: margin
        )
    }
}
#endif
