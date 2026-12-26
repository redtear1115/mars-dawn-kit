#if os(macOS)
import ArgumentParser
import MarsDawnExport
import MarsDawnKit

// MARK: - theme preview

extension MarsDawnCommand.Theme {
    struct Preview: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Render MarsDawn's sample document with a theme.json to a PNG.",
            discussion: """
            Validates the file exactly as theme validate does, then renders the kit's fixed sample \
            document (headings, lists, a quote, a table, code, a Mermaid diagram, math and a rule) \
            with that theme, in the light or dark palette, offscreen through the same WebKit page \
            export uses. Nothing is loaded from the network. The PNG is --width pixels wide \
            (\(ThemePreviewRenderer.widthRange.lowerBound)–\(ThemePreviewRenderer.widthRange.upperBound), \
            default \(ThemePreviewRenderer.defaultWidth)) and as tall as the sample, at most \
            \(ThemePreviewRenderer.maxHeight). -o must name a file in a folder that exists; a \
            symlink or anything other than a regular file at that path is refused, even with \
            --force. Exit codes: 0 written, 1 invalid theme, \
            \(CLIFailure.Code.inputNotFound.rawValue) input not found, \
            \(CLIFailure.Code.outputExists.rawValue) output exists (use --force), \
            \(CLIFailure.Code.exportFailed.rawValue) rendering failed, 64 usage error (including \
            an -o that is refused).
            """
        )

        @Argument(help: ArgumentHelp("The theme.json to preview.", valueName: "file"))
        var file: String

        @Option(help: "Which palette to render: light or dark.")
        var appearance: ThemePreviewRenderer.Appearance

        @Option(name: .shortAndLong, help: ArgumentHelp("Where to write the PNG.", valueName: "out.png"))
        var output: String

        @Option(help: ArgumentHelp(
            "Image width in pixels, \(ThemePreviewRenderer.widthRange.lowerBound)–\(ThemePreviewRenderer.widthRange.upperBound).",
            valueName: "n"
        ))
        var width = ThemePreviewRenderer.defaultWidth

        @Flag(help: "Replace the output file if it already exists.")
        var force = false

        @OptionGroup var options: OutputOptions

        func validate() throws {
            guard ThemePreviewRenderer.widthRange.contains(width) else {
                throw ValidationError(
                    "--width must be between \(ThemePreviewRenderer.widthRange.lowerBound) and "
                        + "\(ThemePreviewRenderer.widthRange.upperBound), but \(width) was given."
                )
            }
        }

        @MainActor
        func run() async throws {
            let status = try await Self.run(
                path: file, appearance: appearance, output: output, width: width, force: force, json: options.json
            )
            if status != 0 { throw ExitCode(status) }
        }

        /// The command's logic with its output sink as a parameter. The theme is validated first:
        /// an invalid one is reported (exit 1) before the output path is looked at or anything is
        /// rendered. `inspect` is for tests (see `ThemePreviewRenderer.render`).
        @MainActor
        static func run(
            path: String,
            appearance: ThemePreviewRenderer.Appearance,
            output: String,
            width: Int = ThemePreviewRenderer.defaultWidth,
            force: Bool = false,
            json: Bool,
            write: (String) -> Void = { print($0) },
            inspect: ((PreviewWKWebView) async throws -> Void)? = nil
        ) async throws -> Int32 {
            guard ThemePreviewRenderer.widthRange.contains(width) else {
                throw ValidationError("--width must be between \(ThemePreviewRenderer.widthRange.lowerBound) and \(ThemePreviewRenderer.widthRange.upperBound), but \(width) was given.")
            }
            let report = try ThemeInput.validate(path: path)
            guard let theme = report.theme else {
                ThemeInput.writeInvalid(report, json: json, write: write)
                return 1
            }
            let destination = try OutputFile.check(output, force: force)
            let result: ThemePreviewRenderer.Result
            do {
                result = try await ThemePreviewRenderer.render(theme: theme, appearance: appearance, width: width, inspect: inspect)
            } catch {
                throw CLIFailure(code: .exportFailed, message: "Preview failed: \(error.localizedDescription)")
            }
            try OutputFile.write(result.png, to: destination, force: force)
            let fields: [String: Any] = [
                "ok": true,
                "output": destination.path,
                "id": theme.id,
                "appearance": appearance.rawValue,
                "width": result.width,
                "height": result.height,
            ]
            write(json ? jsonString(fields) : "Wrote \(destination.path) (\(theme.id), \(appearance.rawValue), \(result.width)×\(result.height))")
            return 0
        }
    }
}
#endif
