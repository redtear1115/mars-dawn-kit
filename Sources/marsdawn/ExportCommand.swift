#if os(macOS)
import ArgumentParser
import Foundation
import MarsDawnExport
import MarsDawnKit

// MARK: - export

extension MarsDawnCommand {
    struct Export: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Export a Markdown file to a paginated PDF, or to PNG images, rendered like MarsDawn's preview.",
            discussion: """
            Runs on its own: the MarsDawn app does not have to be installed. Relative images \
            resolve against the input file's folder. Web images are left out unless \
            --allow-remote-images is given. A newline inside a paragraph is a space, as in \
            CommonMark, unless --breaks is given, and without it a newline between two Chinese \
            or Japanese characters is dropped.

            --format png renders the document as the preview shows it, one continuous page \
            --width pixels wide (\(DocumentImageRenderer.widthRange.lowerBound)–\
            \(DocumentImageRenderer.widthRange.upperBound), default \(DocumentImageRenderer.defaultWidth)), \
            to check how it renders. A page taller than \(DocumentImageRenderer.maxHeight) pixels is cut \
            into several images, always between two blocks, never inside a table, code block or \
            diagram, named <out>-1.png, <out>-2.png and so on. --lines a-b and --heading <text> \
            render only part of the document, widened to whole blocks. --paper, --layout and \
            --toc-title don't apply to a PNG.
            """
        )

        enum Format: String, CaseIterable, ExpressibleByArgument {
            case pdf, png
        }

        @Argument(help: "The Markdown file to export.")
        var file: String

        @Option(help: "What to write: pdf (the default) or png.")
        var format: Format = .pdf

        @Option(name: .shortAndLong, help: "Where to write the PDF. Defaults to the input path with a .pdf extension. With --format png, the PNG, or a folder to write it in; defaults to the input path with a .png extension.")
        var output: String?

        @Option(help: "Preview theme (light palette). Defaults to $MARSDAWN_THEME, or dawn.")
        var theme: PreviewTheme?

        @Option(help: ArgumentHelp("PNG only: render with this theme.json instead of a built-in theme. It is validated as theme validate does.", valueName: "theme.json"))
        var themeFile: String?

        @Option(help: "PNG only: which palette to render, light (the default) or dark.")
        var appearance: ThemePreviewRenderer.Appearance?

        @Option(help: ArgumentHelp(
            "PNG only: image width in pixels, \(DocumentImageRenderer.widthRange.lowerBound)–\(DocumentImageRenderer.widthRange.upperBound) (default \(DocumentImageRenderer.defaultWidth)).",
            valueName: "n"
        ))
        var width: Int?

        @Option(help: ArgumentHelp("PNG only: render only the blocks on lines a to b (counted from 1, as in the editor).", valueName: "a-b"))
        var lines: LineRange?

        @Option(help: ArgumentHelp("PNG only: render only the section under the first heading with this text, up to the next heading of the same or a higher level.", valueName: "text"))
        var heading: String?

        @Option(help: "Paper size.")
        var paper: DocumentExporter.Paper = .a4

        @Option(name: .customLong("layout"), help: "Page layout: document (the default); handbook, the Handbook layout, with wider margins, a 25 mm binding side and every top-level heading on a new page, plus a cover (from the front matter's title, subtitle, version, date, author and logo), a table of contents of the level 1 and 2 headings, \"n / N\" page numbers and PDF bookmarks. handout: a blank notes column on the right of every page (a table too wide for the body may run into it), the front matter's title (or the file name) and date at the top of page 1, and a \"file name · date · n / N\" footer; the date is the front matter's date, else today's. <!--BREAK--> on its own line starts a new page in every layout. manual is deprecated: use handbook. Without --layout, a front-matter line layout: handbook, handout or standard picks it (another value is ignored); --layout wins.")
        var layoutArgument: LayoutArgument?

        var layout: ExportLayout { explicitLayout ?? .document }
        var explicitLayout: ExportLayout? { layoutArgument?.layout }

        static func effectiveLayout(explicit: ExportLayout?, markdown: String) -> ExportLayout {
            explicit ?? ExportLayout.frontMatterLayout(markdown) ?? .document
        }

        @Option(help: ArgumentHelp(
            "Collapsible blocks (<details>, :::spoiler, foldable callouts): expand (the default) prints every one open; as-written prints only the ones written open (<details open>, :::spoiler {state=\"open\"}, > [!tip]+), the others as their summary alone. A summary prints as a bold line either way. With --format png, expand opens every one and as-written leaves them as the preview first shows them.",
            valueName: "mode"
        ))
        var details: DetailsMode = .expand

        @Option(help: "Title of the Handbook layout's table of contents.")
        var tocTitle: String = "Contents"

        @Flag(help: "Load images from the web while rendering.")
        var allowRemoteImages = false

        @Flag(help: "Render every newline inside a paragraph as a line break, as HackMD does.")
        var breaks = false

        @Flag(help: "Replace the output file if it already exists.")
        var force = false

        @OptionGroup var options: OutputOptions

        func outputURL(for input: URL) -> URL {
            if let output {
                return URL(fileURLWithPath: (output as NSString).expandingTildeInPath).standardizedFileURL
            }
            return input.deletingPathExtension().appendingPathExtension("pdf")
        }

        func resolvedTheme(environment: [String: String] = ProcessInfo.processInfo.environment) -> PreviewTheme {
            theme ?? environment["MARSDAWN_THEME"].flatMap(PreviewTheme.init(argument:)) ?? .dawn
        }

        func validate() throws {
            switch format {
            case .pdf:
                let pngOnly: [(String, Bool)] = [
                    ("--theme-file", themeFile != nil), ("--appearance", appearance != nil), ("--width", width != nil),
                    ("--lines", lines != nil), ("--heading", heading != nil),
                ]
                if let given = pngOnly.first(where: \.1) {
                    throw ValidationError("\(given.0) applies only to --format png.")
                }
            case .png:
                if theme != nil, themeFile != nil {
                    throw ValidationError("Pass --theme or --theme-file, not both.")
                }
                if lines != nil, heading != nil {
                    throw ValidationError("Pass --lines or --heading, not both.")
                }
                if let width, !DocumentImageRenderer.widthRange.contains(width) {
                    throw ValidationError(
                        "--width must be between \(DocumentImageRenderer.widthRange.lowerBound) and "
                            + "\(DocumentImageRenderer.widthRange.upperBound), but \(width) was given."
                    )
                }
                if let heading, DocumentImageRenderer.normalizedTitle(heading).isEmpty {
                    throw ValidationError("--heading needs the heading's text.")
                }
            }
        }

        @MainActor
        func run() async throws {
            if format == .png {
                try await runPNG()
                return
            }
            // No MarsDawnApp.require() here: export is the same rendering the app does, and it
            // ships in this package, so it must work with nothing else installed (Homebrew builds
            // and tests the tool on machines that have no MarsDawn.app). `open` still needs it.
            if layoutArgument?.typedManual == true {
                FileHandle.standardError.write(Data((LayoutArgument.deprecationWarning + "\n").utf8))
            }
            let input = try existingFile(file)
            let destination = outputURL(for: input)
            if FileManager.default.fileExists(atPath: destination.path), !force {
                throw CLIFailure(code: .outputExists, message: "\(destination.path) already exists. Pass --force to replace it.")
            }
            let markdown: String
            do {
                markdown = try String(contentsOf: input, encoding: .utf8)
            } catch {
                throw CLIFailure(code: .inputNotFound, message: "Couldn’t read \(input.path) as UTF-8 text.")
            }

            // Write beside the destination first, so a failed export never leaves a partial file.
            let temporary = destination.deletingLastPathComponent()
                .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp.pdf")
            defer { try? FileManager.default.removeItem(at: temporary) }
            let result: DocumentExporter.PDFResult
            do {
                result = try await DocumentExporter.exportPDF(
                    markdown: markdown,
                    to: temporary,
                    theme: resolvedTheme(),
                    baseDirectory: input.deletingLastPathComponent(),
                    allowRemoteImages: allowRemoteImages,
                    paper: paper,
                    softBreaksAsLineBreaks: breaks,
                    layout: Self.effectiveLayout(explicit: explicitLayout, markdown: markdown),
                    details: details,
                    tocTitle: tocTitle,
                    // The file's name without its extension, never its folders (S3 of mars-dawn#432).
                    displayName: input.deletingPathExtension().lastPathComponent,
                    calloutTitles: .preferred()
                )
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
                } else {
                    try FileManager.default.moveItem(at: temporary, to: destination)
                }
            } catch DocumentExporter.ExportError.inputTooLarge(let limit) {
                throw CLIFailure.inputTooLarge(input, limit: limit)
            } catch {
                throw CLIFailure(code: .exportFailed, message: "Export failed: \(error.localizedDescription)")
            }

            var text = "Exported \(destination.path) (\(result.pageCount) page\(result.pageCount == 1 ? "" : "s"))"
            for message in result.diagramErrors {
                text += "\nwarning: Mermaid diagram failed to render: \(message)"
            }
            options.report(
                Self.jsonFields(
                    output: destination.path, pages: result.pageCount, theme: resolvedTheme().id, paper: paper,
                    diagramErrors: result.diagramErrors, diagramErrorDetails: result.diagramErrorDetails
                ),
                text: text
            )
            SkillHint.emitAfterSuccess(json: options.json)
        }

        /// The `--json` result's fields (`report` adds `ok`). This is the published export.v1
        /// schema (marsdawn-mcp, mars-dawn-website), which has `additionalProperties: false`, so
        /// a new field here breaks its readers: the layout, for one, is not reported.
        static func jsonFields(
            output: String, pages: Int, theme: String, paper: DocumentExporter.Paper,
            diagramErrors: [String], diagramErrorDetails: [DocumentExporter.DiagramError]
        ) -> [String: Any] {
            [
                "output": output,
                "pages": pages,
                "theme": theme,
                "paper": paper.rawValue,
                "diagramErrors": diagramErrors,
                "diagramErrorDetails": diagramErrorDetails.map { error -> [String: Any] in
                    var entry: [String: Any] = ["message": error.message]
                    if let fenceLine = error.fenceLine { entry["fenceLine"] = fenceLine }
                    if let line = error.line { entry["line"] = line }
                    return entry
                },
            ]
        }
    }
}
#endif
