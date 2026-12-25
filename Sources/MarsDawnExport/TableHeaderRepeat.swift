#if os(macOS)
import AppKit
import PDFKit
import WebKit

/// Repeats a long table's header at the top of every page it continues onto (mars-dawn-kit#315).
///
/// WebKit prints `thead` once: `display: table-header-group` does not repeat it, and a forced
/// break on a row or row group is ignored. So the table is split into one table per page, each
/// with a copy of the header, and each after the first breaks before. Where the pages end comes
/// from a probe print: an invisible marker at the end of every cell, found again with PDFKit.
/// Column widths are the unsplit table's, held by a zero-height row of that width per table.
///
/// Only a job that saves straight to a file gets this: a print panel can change the paper, and
/// breaks placed for one paper are wrong on another.
///
/// Left as they are: a table with no `thead`, a nested one, one with a `tfoot` or with a cell
/// spanning rows or columns.
enum TableHeaderRepeat {
    /// At most this many probe prints: one per table that crosses a page or row moved over, and
    /// one to confirm.
    static let maxProbes = 40
    /// Kept free at the foot of a planned page, CSS px, for rounding.
    static let slack = 4.0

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
    style.textContent = "." + token + "-row { display: inline-block; width: 0; height: 0; overflow: visible; vertical-align: top;"
      + " color: transparent; font-size: 1px; line-height: 1px; white-space: nowrap; }";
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
        fragments: [{ table: table, key: "T" + t + "H0", rows: rows.map((row, r) => ({ row: row, key: "T" + t + "R" + r })) }],
        index: t,
      });
      mark(table.tHead.rows[0], "T" + t + "H0");
    });
    return eligible.length;
    """

    /// Reads where the probe put each marker (`pages`: key to page index) and splits the first
    /// table that still crosses a page. Returns whether it changed anything.
    static let splitScript = """
    const state = globalThis.marsDawnTables;
    if (!state) return false;
    const breakBefore = "export-page-break";
    // The layout the table prints in: the page `scale` times the printable width, print's table
    // and body rules. Heights and column widths read under it are the printed ones.
    const measuring = (measure) => {
      const style = document.createElement("style");
      style.textContent = "html { width: " + layoutWidth + "px; }"
        + " .markdown-body, [data-theme] .markdown-body { max-width: none; padding: 0; }"
        + " table { display: table; width: auto; overflow: visible; }";
      document.head.append(style);
      try { return measure(); } finally { style.remove(); }
    };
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
    // Starts the table on a new page, with the headings right above it. False if it already does.
    const startOnNewPage = (table) => {
      let first = table;
      while (first.previousElementSibling && /^H[1-6]$/.test(first.previousElementSibling.tagName)) {
        first = first.previousElementSibling;
      }
      if (first.classList.contains(breakBefore)) return false;
      first.classList.add(breakBefore);
      return true;
    };
    for (const entry of state.tables) {
      for (let f = 0; f < entry.fragments.length; f++) {
        const fragment = entry.fragments[f];
        const start = pages[fragment.key];
        if (start === undefined) continue;
        // A page between two tables is the foot of the first one's last row: its text fit, the
        // rest of its box didn't, and the forced break left that page otherwise blank. The row
        // goes over with the next table. If it is the first table's only row, the header would be
        // left alone: the table is put back together and starts on the next page instead.
        const before = entry.fragments[f - 1];
        if (before && start - pages[before.rows[before.rows.length - 1].key] > 1) {
          if (before.rows.length > 1) {
            const moved = before.rows.pop();
            fragment.table.tBodies[0].prepend(moved.row);
            fragment.rows.unshift(moved);
            return true;
          }
          if (f === 1 && startOnNewPage(before.table)) {
            const body = before.rows[0].row.parentElement;
            for (const later of entry.fragments.splice(1)) {
              for (const item of later.rows) body.append(item.row);
              before.rows.push(...later.rows);
              later.table.remove();
            }
            return true;
          }
        }
        const k = fragment.rows.findIndex((r) => pages[r.key] !== undefined && pages[r.key] !== start);
        if (k < 0) continue;
        const table = fragment.table;
        if (k === 0) {
          // The header alone at the foot of a page: the table starts on the next one.
          if (startOnNewPage(table)) return true;
          continue;
        }
        const measured = measuring(() => ({
          header: table.tHead.getBoundingClientRect().height,
          rows: fragment.rows.map((r) => r.row.getBoundingClientRect().height),
          widths: [...table.tHead.rows[0].cells].map((cell) => {
            const css = getComputedStyle(cell);
            const inner = cell.getBoundingClientRect().width - parseFloat(css.paddingLeft) - parseFloat(css.paddingRight)
              - (parseFloat(css.borderLeftWidth) + parseFloat(css.borderRightWidth)) / (css.borderCollapse === "collapse" ? 2 : 1);
            return Math.max(0, Math.floor(inner * 100) / 100);
          }),
        }));
        if (!entry.widths) {
          entry.widths = measured.widths;
          table.tHead.append(sizer(entry.widths));
        }
        // Fill page after page with the rows after the break, header first.
        const moved = fragment.rows.splice(k);
        let next = 0, last = table;
        const added = [];
        while (next < moved.length) {
          let used = measured.header, end = next;
          while (end < moved.length && (end === next || used + measured.rows[k + end] <= capacity)) {
            used += measured.rows[k + end];
            end++;
          }
          const copy = table.cloneNode(false);
          copy.removeAttribute("id");
          copy.classList.add(breakBefore);
          copy.style.marginTop = "0";
          for (const group of table.querySelectorAll(":scope > colgroup")) copy.append(group.cloneNode(true));
          const head = table.tHead.cloneNode(true);
          head.querySelectorAll("[id]").forEach((el) => el.removeAttribute("id"));
          const key = "T" + entry.index + "H" + (entry.fragments.length + added.length);
          for (const marker of head.querySelectorAll("." + token + "-row")) {
            marker.textContent = token + key + "Z";
            state.marks.push(marker);
          }
          copy.append(head);
          let body = null, source = null;
          for (const item of moved.slice(next, end)) {
            if (item.row.parentElement !== source) {
              source = item.row.parentElement;
              body = source.cloneNode(false);
              body.removeAttribute("id");
              copy.append(body);
            }
            body.append(item.row);
          }
          last.after(copy);
          last = copy;
          added.push({ table: copy, key: key, rows: moved.slice(next, end) });
          next = end;
        }
        entry.fragments.splice(f + 1, 0, ...added);
        for (const body of [...table.tBodies]) if (!body.rows.length) body.remove();
        return true;
      }
    }
    return false;
    """

    static let unmarkScript = """
    const state = globalThis.marsDawnTables;
    if (!state) return false;
    for (const span of state.marks) span.remove();
    state.style.remove();
    delete globalThis.marsDawnTables;
    return true;
    """

    /// Each marker's page in `document`. A key found on several pages counts on the last: a
    /// row's cells can end on different pages, and macOS 27.2 also prints what starts a new
    /// page at the foot of the page before (kit#250).
    static func pages(token: String, in document: PDFDocument) -> [String: Int] {
        guard let regex = try? NSRegularExpression(pattern: token + #"(T\d+[RH]\d+)Z"#) else { return [:] }
        var result: [String: Int] = [:]
        for index in 0..<document.pageCount {
            guard let text = document.page(at: index)?.string else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range(at: 1), in: text) else { continue }
                result[String(text[range])] = index
            }
        }
        return result
    }
}

extension DocumentExporter {
    /// Splits the prepared page's long tables so every page of one starts with its header, for
    /// the job `configured` describes. Probe prints go to a private folder that is removed on
    /// every way out. See `TableHeaderRepeat`.
    func repeatTableHeaders(configured: NSPrintOperation, host: NSWindow) async throws {
        let token = "t" + ManualLayout.makeToken().lowercased().filter { $0.isLetter || $0.isNumber }
        let marked = try await webView.callAsyncJavaScript(
            TableHeaderRepeat.markScript, arguments: ["token": token], in: nil, contentWorld: ManualLayout.world
        )
        guard (marked as? Int ?? 0) > 0 else { return }
        let files = FileManager.default
        let work = files.temporaryDirectory.appendingPathComponent("marsdawn-tables-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: work) }

        let info = configured.printInfo
        let margins = layout.pageMargins
        let scale = HandoutLayout.printLayoutScale
        let capacity = Double(info.paperSize.height - margins.top - margins.bottom) * scale - TableHeaderRepeat.slack
        let layoutWidth = Double(layout.printableWidth(paperWidth: info.paperSize.width)) * scale
        for probe in 0..<TableHeaderRepeat.maxProbes {
            try Task.checkCancellation()
            let url = work.appendingPathComponent("probe-\(probe).pdf")
            // A probe that can't print leaves the tables as they are; the real print reports it.
            guard await printPass(like: configured, to: url, host: host), let document = PDFDocument(url: url) else { break }
            let changed = try await webView.callAsyncJavaScript(
                TableHeaderRepeat.splitScript,
                arguments: ["token": token, "pages": TableHeaderRepeat.pages(token: token, in: document), "capacity": capacity, "layoutWidth": layoutWidth],
                in: nil, contentWorld: ManualLayout.world
            )
            try? files.removeItem(at: url)
            guard changed as? Bool == true else { break }
        }
        _ = try await webView.callAsyncJavaScript(TableHeaderRepeat.unmarkScript, arguments: [:], in: nil, contentWorld: ManualLayout.world)
    }
}
#endif
