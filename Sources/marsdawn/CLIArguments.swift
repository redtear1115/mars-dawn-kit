#if os(macOS)
import ArgumentParser
import Foundation
import MarsDawnExport
import MarsDawnKit

func existingFile(_ path: String) throws -> URL {
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
        throw CLIFailure(code: .inputNotFound, message: "No such file: \(url.path)")
    }
    return url
}

/// Resolves a path that must be a directory. The mirror of `existingFile`.
func existingDirectory(_ path: String) throws -> URL {
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
        throw CLIFailure(code: .inputNotFound, message: "No such folder: \(url.path)")
    }
    guard isDirectory.boolValue else {
        throw CLIFailure(code: .inputNotFound, message: "Not a folder: \(url.path)")
    }
    return url
}

/// `--theme` and `$MARSDAWN_THEME` resolve through the theme registry's built-ins only (kit #126,
/// design §7.4): the CLI can't read the app's container without a privacy prompt, so it never
/// loads installed themes, and it doesn't resolve them even if something in the process did.
extension PreviewTheme: ExpressibleByArgument {
    public init?(argument: String) {
        guard let theme = ThemeRegistry.builtIns.themes.first(where: { $0.id == argument.lowercased() }) else { return nil }
        self = theme
    }

    public static var allValueStrings: [String] { ThemeRegistry.builtIns.themes.map(\.id) }
    public var defaultValueDescription: String { id }
}

extension DocumentExporter.Paper: ExpressibleByArgument {}
extension DetailsMode: ExpressibleByArgument {}

extension ExportLayout: ExpressibleByArgument {
    /// `handbook` is the CLI value for the Handbook layout; `manual` is a deprecated alias kept for
    /// scripts that already pass it. Both give `.manual`, so the export and its `--json` result are
    /// the same.
    public init?(argument: String) {
        switch argument {
        case "document": self = .document
        case "handbook", "manual": self = .manual
        case "handout": self = .handout
        default: return nil
        }
    }

    public static var allValueStrings: [String] { ["document", "handbook", "handout"] }
}

/// What `--layout` parses to, remembering whether the user typed the deprecated `manual` (both
/// spellings give `.manual`, so the layout alone can't say).
struct LayoutArgument: ExpressibleByArgument {
    var layout: ExportLayout
    var typedManual = false

    static let deprecationWarning = "warning: --layout manual is deprecated; use --layout handbook"

    init(_ layout: ExportLayout) { self.layout = layout }

    init?(argument: String) {
        guard let layout = ExportLayout(argument: argument) else { return nil }
        self.layout = layout
        typedManual = argument == "manual"
    }

    static var allValueStrings: [String] { ExportLayout.allValueStrings }
    /// Without this the completion scripts offer no values: the default kind is built from CaseIterable.
    static var defaultCompletionKind: CompletionKind { .list(allValueStrings) }
    var defaultValueDescription: String {
        switch layout {
        case .document: "document"
        case .manual: "handbook"
        case .handout: "handout"
        }
    }
}

/// `--lines a-b` (or `--lines a`): a range of source lines, counted from 1.
struct LineRange: ExpressibleByArgument, Equatable {
    var lower: Int
    var upper: Int

    init(lower: Int, upper: Int) {
        self.lower = lower
        self.upper = upper
    }

    init?(argument: String) {
        let parts = argument.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
              let lower = Int(parts[0]), let upper = Int(parts[parts.count - 1]),
              lower >= 1, upper >= lower
        else { return nil }
        self.init(lower: lower, upper: upper)
    }

    var defaultValueDescription: String { "\(lower)-\(upper)" }
}

extension ThemePreviewRenderer.Appearance: ExpressibleByArgument {}
#endif
