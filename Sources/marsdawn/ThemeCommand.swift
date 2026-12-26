#if os(macOS)
import ArgumentParser
import Foundation
import MarsDawnThemes

// MARK: - theme validate

extension MarsDawnCommand {
    struct Theme: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Work with MarsDawn theme files.",
            subcommands: [Validate.self, CSS.self, Preview.self]
        )

        struct Validate: ParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Check a theme.json against every rule a MarsDawn theme must meet.",
                discussion: """
                Runs the same validator the app uses when it installs a theme: the schema, colours, \
                numbers and style options, display strings, the contrast of every colour pair the \
                preview draws, and the thresholds of the scenarios the theme declares. \
                --require-complete is the check for publishing a theme: the syntax and diagram \
                colours, optional otherwise (the app fills them from Dawn), must all be in the file. \
                Exit codes: 0 valid, 1 invalid (each problem is listed with its rule id), \
                \(CLIFailure.Code.inputNotFound.rawValue) input not found, 64 usage error. Only a \
                regular file of at most \(ThemeValidator.maxFileBytes) bytes is read: a symlink, a \
                folder, a FIFO or a device is refused without being opened.
                """
            )

            @Argument(help: ArgumentHelp("The theme.json to check.", valueName: "file"))
            var file: String

            @Flag(help: "Require every colour group (syntax and diagram) in the file, as a published theme must have.")
            var requireComplete = false

            @OptionGroup var output: OutputOptions

            func run() throws {
                let status = try Self.run(path: file, json: output.json, requireComplete: requireComplete)
                if status != 0 { throw ExitCode(status) }
            }

            /// The command's logic with its output sink as a parameter (as `Skill.run`), so tests
            /// can read what it prints without touching the process's stdout. A missing file throws
            /// the CLI-wide `input_not_found` (exit 2), like every other command; anything else wrong
            /// with the file or its content is a validation result (exit 1).
            static func run(path: String, json: Bool, requireComplete: Bool = false, write: (String) -> Void = { print($0) }) throws -> Int32 {
                let report = try ThemeInput.validate(path: path, requireComplete: requireComplete)
                if json {
                    write(ThemeValidateOutput(report).jsonText)
                } else if let theme = report.theme {
                    write("valid: \(theme.id)")
                } else {
                    ThemeInput.writeInvalid(report, json: false, write: write)
                }
                return report.theme == nil ? 1 : 0
            }
        }
    }
}

/// The one way every `theme` subcommand gets a theme from a path (kit #139): `ThemeFileReader`'s
/// file rules, then `ThemeValidator` on the bytes read. `theme css` and `theme preview` use exactly
/// this, so they refuse what `theme validate` refuses, with the same rule ids and exit codes, and
/// what they generate or render from is only ever a `ValidatedTheme`.
enum ThemeInput {
    /// A missing file throws the CLI-wide `input_not_found` (exit 2); anything else wrong with the
    /// file or its content is in the report (exit 1).
    static func validate(path: String, requireComplete: Bool = false) throws -> ThemeValidationReport {
        switch ThemeFileReader.read(path: path) {
        case .success(let data): return ThemeValidator.validate(data: data, requireComplete: requireComplete)
        case .failure(.notFound): throw CLIFailure(code: .inputNotFound, message: "No such file: \(path)")
        case .failure(.refused(let issue)): return ThemeValidationReport(issues: [issue], theme: nil)
        }
    }

    /// Prints an invalid report exactly as `theme validate` does.
    static func writeInvalid(_ report: ThemeValidationReport, json: Bool, write: (String) -> Void) {
        if json {
            write(ThemeValidateOutput(report).jsonText)
        } else {
            let count = report.issues.count
            write((["invalid: \(count) problem\(count == 1 ? "" : "s")"] + report.issues.map { "  \($0)" }).joined(separator: "\n"))
        }
    }
}

/// `theme validate --json`'s output, written with `JSONEncoder` (security review M4), so every
/// string -- including the already-quoted parts of a message -- is escaped by the encoder, never
/// assembled by hand.
struct ThemeValidateOutput: Codable, Equatable {
    var ok: Bool
    var id: String?
    var issues: [ThemeIssue]

    init(_ report: ThemeValidationReport) {
        ok = report.theme != nil
        id = report.theme?.id
        issues = report.issues
    }

    var jsonText: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data(#"{"ok":false,"issues":[]}"#.utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Reads a theme file for `theme validate` (security review L2): `lstat` first, and only a regular
/// file is opened -- a symlink, folder, FIFO, socket or device (`/dev/zero`) is refused without an
/// `open`, so nothing can block or stream forever. The file is then opened with `O_NOFOLLOW` and
/// `O_NONBLOCK`, checked again with `fstat` to be the same regular file `lstat` saw, and read up to
/// one byte past the size cap.
enum ThemeFileReader {
    enum Refusal: Error {
        /// Nothing at that path: the CLI-wide `input_not_found`, not a validation result.
        case notFound
        case refused(ThemeIssue)
    }

    private static func refuse(_ rule: String, _ message: String) -> Refusal {
        .refused(ThemeIssue(rule: rule, path: "", message: message))
    }

    static func read(path: String) -> Result<Data, Refusal> {
        var before = stat()
        guard lstat(path, &before) == 0 else {
            return .failure(errno == ENOENT ? .notFound : refuse("file.unreadable", "the file can't be read"))
        }
        switch before.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFLNK: return .failure(refuse("file.notRegular", "is a symlink; pass the file itself"))
        case S_IFDIR: return .failure(refuse("file.notRegular", "is a folder, not a file"))
        default: return .failure(refuse("file.notRegular", "is not a regular file (a FIFO, socket or device)"))
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .failure(refuse("file.unreadable", "the file can't be read")) }
        defer { close(fd) }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_mode & S_IFMT == S_IFREG,
              after.st_dev == before.st_dev, after.st_ino == before.st_ino
        else { return .failure(refuse("file.notRegular", "changed while it was being opened")) }

        let limit = ThemeValidator.maxFileBytes + 1
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < limit {
            let wanted = min(buffer.count, limit - data.count)
            let got = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, wanted) }
            if got < 0 {
                if errno == EINTR { continue }
                return .failure(refuse("file.unreadable", "the file can't be read"))
            }
            if got == 0 { break }
            data.append(contentsOf: buffer[0..<got])
        }
        if data.count > ThemeValidator.maxFileBytes {
            return .failure(refuse("file.tooLarge", "the file is larger than \(ThemeValidator.maxFileBytes) bytes"))
        }
        return .success(data)
    }
}
#endif
