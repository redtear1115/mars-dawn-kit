#if os(macOS)
import ArgumentParser
import Foundation
import MarsDawnThemes

// MARK: - theme css

extension MarsDawnCommand.Theme {
    struct CSS: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "css",
            abstract: "Print the CSS MarsDawn's preview serves for a theme.json.",
            discussion: """
            Validates the file exactly as theme validate does, then prints the theme's palette \
            block (its light variables, and its dark variables under prefers-color-scheme: dark) \
            followed by its generated style rules, all scoped to its id: byte for byte what the \
            preview serves for it. --json prints {"ok": true, "id", "variables", "rules"}, where \
            variables is the palette block and rules the style rules (empty for a theme with no \
            style options), each exactly as served. An invalid theme prints its problems as theme \
            validate does. Exit codes: 0 printed, 1 invalid, \
            \(CLIFailure.Code.inputNotFound.rawValue) input not found, 64 usage error.
            """
        )

        @Argument(help: ArgumentHelp("The theme.json to generate CSS for.", valueName: "file"))
        var file: String

        @OptionGroup var output: OutputOptions

        func run() throws {
            let status = try Self.run(path: file, json: output.json)
            if status != 0 { throw ExitCode(status) }
        }

        /// The command's logic with its output sink as a parameter, like `Validate.run`. `write`
        /// gets the whole output in one call, with no newline added: the text form is the CSS
        /// itself, ending in a newline.
        static func run(path: String, json: Bool, write: (String) -> Void = { print($0, terminator: "") }) throws -> Int32 {
            let report = try ThemeInput.validate(path: path)
            guard let theme = report.theme else {
                ThemeInput.writeInvalid(report, json: json) { write($0 + "\n") }
                return 1
            }
            let css: ThemeCSSOutput
            do throws(ThemeCSSGenerator.Refusal) {
                css = ThemeCSSOutput(id: theme.id, variables: try ThemeCSSGenerator.variables(for: theme),
                                     rules: try ThemeCSSGenerator.rules(for: theme).css)
            } catch {
                // A validated theme the generator still refuses: the kit's own fault, reported as
                // an invalid result (the refusal carries no text from the file).
                ThemeInput.writeInvalid(ThemeValidationReport(issues: [ThemeIssue(rule: "css.refused", path: "", message: error.description)], theme: nil),
                                        json: json) { write($0 + "\n") }
                return 1
            }
            write(json ? css.jsonText + "\n" : css.text)
            return 0
        }
    }
}

/// `theme css`'s output (kit #139). `variables` is the theme's block of `themes.css` and `rules`
/// its part of the rules spliced into `preview.css`, each byte for byte as the preview serves
/// them, so a port of the generator can be checked against these two strings exactly.
struct ThemeCSSOutput: Codable, Equatable {
    var ok = true
    var id: String
    var variables: String
    var rules: String

    /// The stylesheet as text: the palette block, a newline, then the rules (which end in one).
    var text: String { variables + "\n" + rules }

    var jsonText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(self)) ?? Data(#"{"ok":false,"issues":[]}"#.utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
#endif
