#if os(macOS)
import AppKit
import Foundation
import MarsDawnExport
import MarsDawnKit
import OSLog

// Experiment harness for kit #321 (not shipped). In one process it measures
//   A. the pure-Swift Markdown -> HTML stage (MarkdownRenderer.renderResult), many iterations;
//   B. a full PDF export (exportPDF), cold (first) and warm (next ones);
//   C. the os_signpost intervals the exporter already emits ("template", "render", "push",
//      "waitForContent", "paginate"), read back from the process's own log store.
// Usage: marsdawn-bench <document.md> <document|manual|handout> <renderIters> <exportRuns>

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 4, let renderIters = Int(args[2]), let exportRuns = Int(args[3]) else {
    FileHandle.standardError.write(Data("usage: marsdawn-bench <doc.md> <document|manual|handout> <renderIters> <exportRuns>\n".utf8))
    exit(64)
}
let docURL = URL(fileURLWithPath: args[0])
let layout = ExportLayout(rawValue: args[1]) ?? .document

func ms(_ d: Duration) -> Double {
    Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}
func median(_ xs: [Double]) -> Double {
    let s = xs.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

// Sync on purpose: the async overload has a different cost profile (it hops off the caller's task).
func renderSync(_ markdown: String, _ options: MarkdownRenderer.Options) -> MarkdownRenderer.RenderResult {
    MarkdownRenderer.renderResult(markdown, options: options)
}

let application = NSApplication.shared
application.setActivationPolicy(.prohibited)

Task { @MainActor in
    do {
        let markdown = try String(contentsOf: docURL, encoding: .utf8)
        let base = docURL.deletingLastPathComponent()
        let clock = ContinuousClock()

        // A. pure-Swift render stage
        let options = MarkdownRenderer.Options.preview(baseDirectory: base)
        var renderTimes: [Double] = []
        var htmlBytes = 0
        for _ in 0..<renderIters {
            let t0 = clock.now
            let r = renderSync(markdown, options)
            renderTimes.append(ms(clock.now - t0))
            htmlBytes = r.html.utf8.count
        }
        print("render_swift_ms median=\(String(format: "%.2f", median(renderTimes))) min=\(String(format: "%.2f", renderTimes.min() ?? 0)) max=\(String(format: "%.2f", renderTimes.max() ?? 0)) n=\(renderIters) md_bytes=\(markdown.utf8.count) html_bytes=\(htmlBytes)")

        // B. full export, cold + warm
        let started = Date()
        var totals: [Double] = []
        var pages = 0
        for i in 0..<exportRuns {
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("kit321-bench-\(i).pdf")
            try? FileManager.default.removeItem(at: out)
            let t0 = clock.now
            let result = try await DocumentExporter.exportPDF(
                markdown: markdown, to: out, theme: PreviewTheme.named("dawn"), baseDirectory: base,
                allowRemoteImages: false, layout: layout, displayName: docURL.deletingPathExtension().lastPathComponent
            )
            totals.append(ms(clock.now - t0))
            pages = result.pageCount
            try? FileManager.default.removeItem(at: out)
        }
        let warm = Array(totals.dropFirst())
        print("export_total_ms cold=\(String(format: "%.1f", totals[0])) warm_median=\(String(format: "%.1f", warm.isEmpty ? 0 : median(warm))) warm_min=\(String(format: "%.1f", warm.min() ?? 0)) warm_max=\(String(format: "%.1f", warm.max() ?? 0)) runs=\(exportRuns) pages=\(pages)")
        print("export_all_ms " + totals.map { String(format: "%.1f", $0) }.joined(separator: " "))

        // C. signpost intervals from this process
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(at: store.position(date: started), matching: NSPredicate(format: "subsystem == %@", "dev.southern-light.marsdawn-kit"))
        var begins: [UInt64: (String, Date)] = [:]
        var byName: [String: [Double]] = [:]
        for case let e as OSLogEntrySignpost in entries {
            switch e.signpostType {
            case .intervalBegin: begins[e.signpostIdentifier] = (e.signpostName, e.date)
            case .intervalEnd:
                if let (name, t) = begins.removeValue(forKey: e.signpostIdentifier) {
                    byName[name, default: []].append(e.date.timeIntervalSince(t) * 1000)
                }
            default: break
            }
        }
        for (name, xs) in byName.sorted(by: { $0.key < $1.key }) {
            let first = xs[0]
            let rest = Array(xs.dropFirst())
            print("signpost \(name) n=\(xs.count) first_ms=\(String(format: "%.1f", first)) warm_median_ms=\(String(format: "%.1f", rest.isEmpty ? 0 : median(rest)))")
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("bench error: \(error)\n".utf8))
        exit(1)
    }
}
application.run()
#else
print("macOS only")
#endif
