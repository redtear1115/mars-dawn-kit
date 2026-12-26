#if os(macOS)
import AppKit
import ArgumentParser
import Foundation
import MarsDawnExport
import MarsDawnKit
import MarsDawnThemes

/// `marsdawn`: open Markdown in MarsDawn, or export it to PDF, from a shell or an LLM agent.
struct MarsDawnCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "marsdawn",
        abstract: "Open Markdown documents in MarsDawn or export them to PDF.",
        discussion: """
        export renders on its own and needs nothing else installed. open hands the files to the \
        MarsDawn app, so it needs the app, from the Mac App Store: \(MarsDawnApp.storeURL)
        Pass --json for machine-readable results. Exit codes: 0 success, 1 invalid theme (theme commands only), \
        \(CLIFailure.Code.inputNotFound.rawValue) input not found, \
        \(CLIFailure.Code.appNotInstalled.rawValue) MarsDawn not installed (open only), \(CLIFailure.Code.outputExists.rawValue) output exists \
        (use --force), \(CLIFailure.Code.exportFailed.rawValue) export failed or input too large, \(CLIFailure.Code.appCannotOpenFolders.rawValue) this MarsDawn \
        can't show a folder (open only), \(CLIFailure.Code.skillInstallFailed.rawValue) skill --install couldn't write the file, 64 usage error (a bad option or value is plain text; with --json, command-checked refusals carry a kind, like open --wait's wait_out_of_range, skill --install's skill_differs, and theme preview's refused -o).
        """,
        version: MarsDawnCLI.version,
        subcommands: [Open.self, Export.self, Skill.self, Theme.self]
    )
}

// MARK: - Shared

struct OutputOptions: ParsableArguments {
    @Flag(help: "Print a JSON result on stdout instead of text.")
    var json = false

    /// A line printer in a struct. A task-local that holds a bare closure crashes (signal 11) the
    /// moment a test sets it, in a release build on Swift 6.3.3 (Xcode 26.6); wrapping the closure
    /// in a struct is what avoids it (#238). The same goes for `MarsDawnApp.LocateOverride` and
    /// `Open.Opener`. Nothing but tests ever sets one.
    struct Sink: Sendable {
        let call: @Sendable (String) -> Void
        init(_ call: @escaping @Sendable (String) -> Void) { self.call = call }
    }

    /// Where `report` prints. Tests set it, per task, to read what a command printed without
    /// redirecting file descriptor 1 for the whole process; nil prints to stdout.
    @TaskLocal static var sink: Sink?

    func report(_ fields: [String: Any], text: String) {
        let emit = Self.sink?.call ?? { print($0) }
        if json {
            var object = fields
            object["ok"] = true
            emit(jsonString(object))
        } else {
            emit(text)
        }
    }
}

func jsonString(_ object: [String: Any]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    return String(decoding: data, as: UTF8.self)
}

func printJSON(_ object: [String: Any]) {
    print(jsonString(object))
}

/// What `--json` prints for a `CLIFailure`.
func failureJSONObject(_ failure: CLIFailure) -> [String: Any] {
    ["ok": false, "error": failure.kind, "message": failure.message]
}

/// A failure with a stable exit code and a machine-readable kind.
///
/// The kind is its own value, not derived from the code alone: two kinds can share an exit code
/// (`export_failed` and `input_too_large` both exit 5).
struct CLIFailure: Error, CustomStringConvertible {
    /// The exit code, and the kind each code reports unless a failure names another.
    enum Code: Int32 {
        case inputNotFound = 2
        case appNotInstalled = 3
        case outputExists = 4
        case exportFailed = 5
        case appCannotOpenFolders = 6
        case skillInstallFailed = 7

        var kind: String {
            switch self {
            case .inputNotFound: "input_not_found"
            case .appNotInstalled: "app_not_installed"
            case .outputExists: "output_exists"
            case .exportFailed: "export_failed"
            case .appCannotOpenFolders: "app_cannot_open_folders"
            case .skillInstallFailed: "skill_install_failed"
            }
        }
    }

    /// Kinds that share another kind's exit code.
    enum SharedKind: String, CaseIterable {
        /// The input is over the renderer's byte cap (`ParseLimits.defaultMaxBytes`); nothing was
        /// rendered or written. Exits 5, like `export_failed`.
        case inputTooLarge = "input_too_large"
        /// `export --format png --heading` named a heading the document doesn't have (kit #243);
        /// nothing was rendered or written. Exits 2, like `input_not_found`: what was asked for
        /// isn't there.
        case headingNotFound = "heading_not_found"

        var code: Code {
            switch self {
            case .inputTooLarge: .exportFailed
            case .headingNotFound: .inputNotFound
            }
        }
    }

    let code: Code
    /// The machine-readable kind `--json` prints as `error`.
    let kind: String
    let message: String
    var description: String { message }

    init(code: Code, message: String) {
        self.code = code
        self.kind = code.kind
        self.message = message
    }

    init(_ shared: SharedKind, message: String) {
        self.code = shared.code
        self.kind = shared.rawValue
        self.message = message
    }

    /// `export` refused an input over the byte cap.
    static func inputTooLarge(_ input: URL, limit: Int) -> CLIFailure {
        CLIFailure(
            .inputTooLarge,
            message: "\(input.path) is larger than \(limit.formatted(.number.grouping(.never))) bytes "
                + "(\(limit.formatted(.byteCount(style: .memory)))), the most marsdawn renders. Nothing was written."
        )
    }

    /// Wording approved by the owner (#165).
    static func appCannotOpenFolders(app: URL) -> CLIFailure {
        CLIFailure(
            code: .appCannotOpenFolders,
            message: "This version of MarsDawn can't show a folder from the command line; that needs "
                + "an update to MarsDawn. Nothing was opened. Open the files without the folder, or "
                + "use File > Open Folder… in MarsDawn. (App: \(app.path))"
        )
    }

    static func appNotInstalled() -> CLIFailure {
        CLIFailure(code: .appNotInstalled, message: "MarsDawn is not installed. open needs the app, from the Mac App Store: \(MarsDawnApp.storeURL) (export works without it).")
    }

    /// `appNotInstalled`, but naming why `$MARSDAWN_APP_PATH` was rejected. Same code and kind
    /// (`app_not_installed`): nothing that reads the exit code or the JSON `error` field needs to
    /// change, only the `message`.
    static func appPathOverrideRejected(_ reason: String) -> CLIFailure {
        CLIFailure(code: .appNotInstalled, message: "$MARSDAWN_APP_PATH was ignored: \(reason)")
    }
}

/// The status `marsdawn` exits with for an error: a `CLIFailure`'s own code, `WaitRangeFailure`'s
/// or `SkillInstallFailure`'s own code, and otherwise ArgumentParser's — 64 for a usage error, 0
/// for `--help` and `--version`.
func cliExitCode(for error: Error) -> Int32 {
    if let failure = error as? CLIFailure { return failure.code.rawValue }
    if error is WaitRangeFailure { return WaitRangeFailure.exitCode }
    if error is SkillInstallFailure { return SkillInstallFailure.exitCode }
    if error is OutputPathFailure { return OutputPathFailure.exitCode }
    return MarsDawnCommand.exitCode(for: error).rawValue
}

/// `--wait` outside 0–30 (plan L4). A separate type from `CLIFailure`: this is a usage error, so
/// it exits `64`, the codebase's own convention for one (every other `Open` validation error, such
/// as `--line` out of range, throws ArgumentParser's `ValidationError` and gets `64` the same way).
/// The plan's draft said exit `2`, but `2` is already `CLIFailure.Code.inputNotFound`'s number for
/// an unrelated failure, so a bad `--wait` can't reuse it without two different failures sharing one
/// code. Kept as its own type rather than a `ValidationError`, both because `run()` must throw it
/// as the very first thing it does — before resolving targets, folders or the app — and
/// `validate()` runs too early for that, and because it carries a stable machine-readable
/// `wait_out_of_range` kind for `--json`, which a plain `ValidationError` doesn't support.
struct WaitRangeFailure: Error, CustomStringConvertible {
    let value: Int
    var message: String { "--wait must be between 0 and 30 seconds, but \(value) was given." }
    var description: String { message }
    static let exitCode: Int32 = 64
    static let kind = "wait_out_of_range"
}

/// `skill --install` refuses to write, for a reason the person can fix rather than a runtime
/// failure: a different `SKILL.md` already at the target without `--force`, the target being a
/// symlink that escapes the folder it's meant to stay in, the target being something other than a
/// plain file (a folder, a FIFO, …), or an existing file that can't even be read to compare. A
/// usage error like `WaitRangeFailure` (#120): it exits `64`, not one of `CLIFailure.Code`'s
/// runtime codes, and carries its own machine-readable `kind` for `--json`.
struct SkillInstallFailure: Error, CustomStringConvertible {
    enum Kind: String, CaseIterable {
        /// A `SKILL.md` is already at the target and its bytes differ from this version's.
        case differs = "skill_differs"
        /// The target path is a symlink whose resolved destination is outside the target folder.
        case unsafeSymlink = "skill_unsafe_symlink"
        /// Something is at the target path (or at what a safe symlink there resolves to) that
        /// isn't a plain file — a folder, a FIFO, a socket, a device. Refused unconditionally,
        /// `--force` included: replacing a folder isn't "replacing a file", and `--force` only
        /// ever means "yes, overwrite the differing SKILL.md I asked about."
        case notAFile = "skill_target_not_a_file"
        /// A plain file is already at the target, but it couldn't be read to compare against this
        /// version's skill (permission denied, most likely). Treated as differing: refused without
        /// `--force`, same as bytes that don't match, rather than guessed at and silently replaced.
        case unreadable = "skill_unreadable"
    }

    let kind: Kind
    let message: String
    var description: String { message }
    static let exitCode: Int32 = 64
}

/// Where MarsDawn is installed. Replaceable for tests.
enum MarsDawnApp {
    /// The app's Mac App Store listing, which `open`'s help and its not-installed error point to.
    /// The URL has no country, so it opens each visitor's own storefront.
    static let storeURL = "https://apps.apple.com/app/id6812925073"

    static let bundleIdentifier = "dev.southern-light.marsdawn"

    /// What `resolveOverride` found for `$MARSDAWN_APP_PATH`, once the variable is known to be set.
    enum OverrideOutcome: Equatable {
        /// Nothing exists at the override path.
        case notFound
        /// A bundle exists there and its `CFBundleIdentifier` is `MarsDawnApp.bundleIdentifier` or a
        /// `MarsDawnApp.bundleIdentifier.*` copy.
        case app(URL)
    }

    /// `$MARSDAWN_APP_PATH` only stands in for MarsDawn itself, never for an arbitrary app: whoever
    /// sets it in the agent's environment could already put a fake `marsdawn` first on `PATH`, so
    /// this isn't a security boundary — it only catches an override left pointing at a deleted test
    /// copy or another app by accident. A throwaway verification copy's bundle id (like
    /// `dev.southern-light.marsdawn.verify-3`) still passes; the bare id with a trailing dot and
    /// nothing after it does not.
    ///
    /// A pure function of its arguments — no global state, no filesystem writes, nothing process-
    /// wide — so tests call it directly with fixed inputs instead of mutating `ProcessInfo`'s
    /// environment or a shared `locate` closure. `nil` means `$MARSDAWN_APP_PATH` wasn't set in
    /// `environment` at all, and the caller should fall back to the normal lookup.
    static func resolveOverride(
        environment: [String: String],
        bundleIdentifier readBundleIdentifier: (URL) -> String?,
        stderr: (String) -> Void
    ) throws -> OverrideOutcome? {
        guard let override = environment["MARSDAWN_APP_PATH"] else { return nil }
        stderr("marsdawn: using $MARSDAWN_APP_PATH override: \(override)\n")
        guard FileManager.default.fileExists(atPath: override) else { return .notFound }
        let url = URL(fileURLWithPath: override)
        guard let identifier = readBundleIdentifier(url) else {
            throw CLIFailure.appPathOverrideRejected("\(url.path) has no readable CFBundleIdentifier in its Info.plist.")
        }
        let ownPrefix = "\(bundleIdentifier)."
        let isOwnCopy = identifier.hasPrefix(ownPrefix) && identifier.count > ownPrefix.count
        guard identifier == bundleIdentifier || isOwnCopy else {
            throw CLIFailure.appPathOverrideRejected(
                "\(url.path)'s bundle id is \(identifier), not \(bundleIdentifier) or a \(ownPrefix)* copy."
            )
        }
        return .app(url)
    }

    /// Replaceable for tests. Its default calls the pure `resolveOverride` with the process's own
    /// environment, Info.plist reader and stderr.
    nonisolated(unsafe) static var locate: () throws -> URL? = {
        switch try resolveOverride(
            environment: ProcessInfo.processInfo.environment,
            bundleIdentifier: bundleIdentifier(at:),
            stderr: { FileHandle.standardError.write(Data($0.utf8)) }
        ) {
        case .app(let url): return url
        case .notFound: return nil
        case nil: return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
        }
    }

    /// A `locate` replacement in a struct, not a bare closure (see `OutputOptions.Sink`, #238).
    struct LocateOverride: Sendable {
        let call: @Sendable () throws -> URL?
        init(_ call: @escaping @Sendable () throws -> URL?) { self.call = call }
    }

    /// Like `locate`, but per task: a test that sets it never changes what another running test
    /// sees. Nil outside tests.
    @TaskLocal static var locateOverride: LocateOverride?

    static func require() throws -> URL {
        guard let url = try (locateOverride?.call ?? locate)() else { throw CLIFailure.appNotInstalled() }
        return url
    }

    /// The Info.plist key an app sets once it can take a folder from `open` and show it in the
    /// sidebar. It names a capability, not a version, so the CLI asks the app it will actually
    /// launch rather than guessing from a number (#165).
    static let opensFoldersKey = "MarsDawnOpensFolders"

    /// Whether the app at `url` declares it can take a folder. Replaceable for tests.
    nonisolated(unsafe) static var opensFolders: (URL) -> Bool = { url in
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist) else { return false }
        return (info[opensFoldersKey] as? Bool) == true
    }

    /// The Info.plist key an app sets once it posts back whether a folder actually attached
    /// (PLAN #69 slice B). Gated the same way as `opensFoldersKey`: a capability, read from the
    /// app the CLI will actually launch.
    static let reportsFolderStatusKey = "MarsDawnReportsFolderStatus"

    /// Whether the app at `url` declares it reports folder status. Replaceable for tests.
    nonisolated(unsafe) static var reportsFolderStatus: (URL) -> Bool = { url in
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist) else { return false }
        return (info[reportsFolderStatusKey] as? Bool) == true
    }

    /// `CFBundleIdentifier` from a bundle's Info.plist, or nil if it's missing or unreadable.
    static func bundleIdentifier(at url: URL) -> String? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: plist) else { return nil }
        return info["CFBundleIdentifier"] as? String
    }
}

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

// MARK: - open

/// One file `open` hands to MarsDawn, with the line it should land on.
struct OpenTarget: Equatable {
    var url: URL
    var line: Int?
}

extension MarsDawnCommand {
    struct Open: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Open Markdown files in MarsDawn for review. Needs the MarsDawn app, from the Mac App Store.",
            discussion: """
            A folder argument opens in the window's sidebar instead of as a document, so \
            `marsdawn open .` shows the current directory; --folder does the same alongside files. \
            A window's sidebar shows one folder, so naming two is a usage error, and there is no \
            -a: VS Code's -a adds a second root, which MarsDawn has no way to do.
            Showing a folder needs a MarsDawn that can take one. With an app that can't, open \
            refuses before opening anything and exits \(CLIFailure.Code.appCannotOpenFolders.rawValue); files on their own open as before.
            With an app that also reports back, --folder's JSON result carries a "status" once the \
            wait ends: "attached", "needsUser" (see "waitingFor"), "declined", "failed", \
            "attachedDifferentFolder", "full", "unavailable" or "unknown". --wait sets how long to \
            wait for it, in seconds (0–30, default 2); --wait 0, or an app that doesn't report back, \
            skips waiting and reports nothing beyond "requested": true, exactly as before this existed.
            A file argument can name a line: `notes.md:120` opens notes.md and lands on line 120. \
            A column after the line, as in `notes.md:120:8`, is accepted and ignored. An argument \
            that names a file which exists is always the whole filename, so a file called \
            `weird:12` still opens as itself.
            --line says the same thing for a single file, and is the way to ask for a line on a \
            path that itself ends in a colon and digits. Lines run from \
            \(RevealRequest.lineRange.lowerBound) to \(RevealRequest.lineRange.upperBound).
            """
        )

        @Argument(help: ArgumentHelp("Markdown files to open, each optionally as path:line. A folder opens in the sidebar.", valueName: "path"))
        var files: [String] = []

        @Option(name: .long, help: ArgumentHelp("Line to land on. Needs exactly one file.", valueName: "n"))
        var line: Int?

        @Option(name: .long, parsing: .singleValue,
                help: ArgumentHelp("Folder to show in the window's sidebar, alongside the files. One only.", valueName: "path"))
        var folder: [String] = []

        /// Not a feature. People and agents arrive with VS Code's muscle memory, and an error
        /// naming `--folder` teaches them more than "unknown option '-a'" does.
        @Flag(name: .customShort("a"), help: .hidden)
        var vsCodeAdd = false

        /// For an agent opening files mid-task: MarsDawn opens them without coming to the front,
        /// so the window the user is working in keeps focus (#59).
        @Flag(name: .long, help: "Open without bringing MarsDawn to the front.")
        var background = false

        /// PLAN #69 slice B: how long to wait for the app's own report of what happened to
        /// `--folder`, once both the app and this build support it. 0 skips waiting, and skips
        /// sending the token at all — the byte-identical, pre-slice-B `requested`-only path.
        @Option(name: .long, help: ArgumentHelp(
            "Seconds to wait for MarsDawn's report on --folder (0–30, 0 to skip). Only takes effect "
                + "with --folder; a value outside 0–30 is a usage error either way.",
            valueName: "seconds"
        ))
        var wait = 2

        @OptionGroup var output: OutputOptions

        static let waitRange = 0...30

        func validate() throws {
            if vsCodeAdd {
                throw ValidationError(Open.noDashA)
            }
            guard folder.count <= 1 else {
                throw ValidationError(
                    "--folder takes one folder, but \(folder.count) were given. A MarsDawn window's "
                        + "sidebar shows one folder at a time."
                )
            }
            // Not here: ArgumentParser wraps whatever `validate()` throws in its own internal
            // `CommandError`, which would swallow `WaitRangeFailure`'s own JSON `error` kind behind
            // its generic text-only error formatting. `run()` throws it directly instead, as the
            // first thing it does, before anything is sent — the same shape `CLIFailure` already
            // uses.
            guard !files.isEmpty || !folder.isEmpty else {
                throw ValidationError("Nothing to open. Give a file, a folder, or --folder <path>.")
            }
            // A folder may arrive as a directory argument, as --folder, or both; more than one is
            // a usage error either way (#104). Checked here, in validate(), rather than only in
            // run()'s resolvedFolders(): ArgumentParser knows which subcommand's usage to print
            // for an error thrown from validate(), so `open`'s own usage line prints instead of
            // the top-level `Usage: marsdawn <subcommand>`. This doesn't call resolvedFolders()
            // itself: that also checks the folder exists, throwing a plain CLIFailure, and
            // ArgumentParser wraps whatever validate() throws in its own ParserError, which would
            // hide CLIFailure's exit code and JSON `error` kind behind ArgumentParser's own
            // (`aFolderThatIsntThereOrIsntAFolderIsReported` still exercises that path, via
            // run()). This only dedups syntactically, with no filesystem access, so a genuinely
            // missing folder still surfaces from resolvedFolders() in run(), as before.
            let folderCandidates = Open.distinctFolderCandidates(files: files, folder: folder)
            guard folderCandidates.count <= 1 else {
                throw ValidationError(
                    "More than one folder was given (\(folderCandidates.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", "))). "
                        + "A MarsDawn window's sidebar shows one folder at a time."
                )
            }
            let directories = files.filter(Open.isDirectory)
            let fileArguments = files.count - directories.count
            // A folder with no line to land on, named whichever way it arrived: a directory
            // argument, or --folder with no file argument at all (#104).
            if line != nil, fileArguments == 0, let onlyFolder = directories.first ?? folder.first {
                throw ValidationError(
                    "--line needs a file, but \(onlyFolder) is a folder. A folder opens in the sidebar "
                        + "and has no line to land on."
                )
            }
            guard line == nil || fileArguments == 1 else {
                throw ValidationError(
                    "--line needs exactly one file, but \(fileArguments) were given. "
                        + "Write the line on each file instead, as path:line."
                )
            }
            if let line, !RevealRequest.lineRange.contains(line) {
                throw ValidationError(Open.outOfRange(line))
            }
        }

        static let noDashA = "MarsDawn has no -a. Use --folder <path> to show a folder in the "
            + "window's sidebar. It isn't VS Code's -a: a MarsDawn window's sidebar shows one "
            + "folder, so --folder sets that folder rather than adding a second one."

        static func isDirectory(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            let expanded = (path as NSString).expandingTildeInPath
            return FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory) && isDirectory.boolValue
        }

        static func outOfRange(_ line: Int) -> String {
            "Line \(line) is out of range: lines run from "
                + "\(RevealRequest.lineRange.lowerBound) to \(RevealRequest.lineRange.upperBound)."
        }

        static func fileExists(_ path: String) -> Bool {
            FileManager.default.fileExists(atPath: (path as NSString).expandingTildeInPath)
        }

        /// The distinct folder candidates named by directory arguments and `--folder` together, in
        /// the order given and without repeats — the same source list `resolvedFolders()` resolves,
        /// but deduped by the path's own syntax only, with no filesystem access (`standardizedFileURL`
        /// normalizes "." and ".." without touching disk or requiring the path to exist). Used by
        /// `validate()` (#104) to catch "more than one folder" purely as a usage error, and by
        /// `resolvedFolders()`, which still resolves and checks existence for each one.
        static func distinctFolderCandidates(files: [String], folder: [String]) -> [String] {
            var seen = Set<String>()
            var candidates: [String] = []
            for path in files.filter(Open.isDirectory) + folder {
                let key = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
                if seen.insert(key).inserted { candidates.append(path) }
            }
            return candidates
        }

        /// Resolves every argument to a file and the line it asked for. A line the app would have
        /// to guess at is a usage error here, before anything is sent.
        func resolvedTargets(fileExists: (String) -> Bool = Open.fileExists) throws -> [OpenTarget] {
            try files.filter { !Open.isDirectory($0) }.map { argument in
                let parsed = RevealRequest.parseArgument(argument, fileExists: fileExists)
                let url = try existingFile(parsed.path)
                guard let requested = parsed.line ?? line else {
                    return OpenTarget(url: url, line: nil)
                }
                guard RevealRequest.lineRange.contains(requested) else {
                    throw ValidationError(Open.outOfRange(requested) + " \(parsed.path) asked for one.")
                }
                // What travels is the resolved, standardized path, so the app can match it against
                // an open document's URL without touching the filesystem with it itself.
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                guard let request = RevealRequest(path: resolved.path, line: requested) else {
                    throw ValidationError("Can’t send a line for \(resolved.path): MarsDawn won’t accept that path.")
                }
                return OpenTarget(url: URL(fileURLWithPath: request.path), line: request.line)
            }
        }

        /// The folders to show, from directory arguments and `--folder` alike, in the order
        /// given and without repeats. A window's sidebar shows one folder, so more than one is
        /// a usage error rather than a silent choice between them.
        func resolvedFolders() throws -> [URL] {
            var seen = Set<String>()
            var folders: [URL] = []
            for path in Open.distinctFolderCandidates(files: files, folder: folder) {
                let url = try existingDirectory(path)
                if seen.insert(url.path).inserted { folders.append(url) }
            }
            guard folders.count <= 1 else {
                throw ValidationError(
                    "More than one folder was given (\(folders.map(\.lastPathComponent).joined(separator: ", "))). "
                        + "A MarsDawn window's sidebar shows one folder at a time."
                )
            }
            return folders
        }

        /// The failure `open` must stop with before sending anything, or nil to go ahead: folders
        /// asked of an app that doesn't declare it can take one. Files alone never ask.
        static func folderRefusal(folders: [URL], app: URL) -> CLIFailure? {
            guard !folders.isEmpty, !MarsDawnApp.opensFolders(app) else { return nil }
            return CLIFailure.appCannotOpenFolders(app: app)
        }

        /// How the app is asked to open things: brought to the front unless `--background`.
        func openConfiguration() -> NSWorkspace.OpenConfiguration {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = !background
            return configuration
        }

        @MainActor
        func run() async throws {
            guard Open.waitRange.contains(wait) else { throw WaitRangeFailure(value: wait) }
            let targets = try resolvedTargets()
            let folders = try resolvedFolders()
            let app = try MarsDawnApp.require()
            // Before anything is sent: an app that can't take a folder shows an error dialog for
            // it (#165), so asking would leave a person with an error and an agent with "ok".
            if let refusal = Open.folderRefusal(folders: folders, app: app) { throw refusal }
            // Files asking for the same line travel in one event; the line applies to all of them.
            // With the app not running, behind the cold-launch lock, so `open`s started together
            // launch it once and none of their files is dropped (mars-dawn#514).
            if !targets.isEmpty {
                try await ColdLaunchEnvironment.gate.run(app: app) {
                    for group in RevealEvent.groups(for: targets) {
                        let configuration = openConfiguration()
                        configuration.appleEvent = RevealEvent.openDocuments(urls: group.urls, line: group.line, background: background)
                        if let opener = Self.opener {
                            try await opener.call(group.urls, app, configuration)
                        } else {
                            _ = try await NSWorkspace.shared.open(group.urls, withApplicationAt: app, configuration: configuration)
                        }
                    }
                }
            }
            // Folders travel on their own, with no reveal line: a folder has no line to land on.
            // PLAN #69 slice B: with an app that reports back and --wait > 0, a one-time token
            // rides this event and we wait for its answer; otherwise this sends exactly what
            // `open --folder` always has.
            var folderStatus: FolderStatusRequest.Result?
            if let folder = folders.first {
                let configuration = openConfiguration()
                let capable = MarsDawnApp.reportsFolderStatus(app)
                // A test's `opener` stands in for the folder's send too, so none reaches NSWorkspace.
                let folderOpener = Self.opener.map { stub in
                    FolderStatusOpener(open: { urls, app, configuration in try await stub.call(urls, app, configuration) })
                } ?? FolderStatusEnvironment.opener
                folderStatus = try await FolderStatusRequest.send(
                    folder: folder, app: app, wait: wait, capable: capable, configuration: configuration,
                    opener: folderOpener, notifier: FolderStatusEnvironment.notifier
                )
            }
            var fields: [String: Any] = [
                "opened": targets.map { target -> [String: Any] in
                    guard let line = target.line else { return ["path": target.url.path] }
                    return ["path": target.url.path, "line": line]
                },
                "app": app.path,
            ]
            // `requested`, not `attached`: this command hands the folder to the app and returns.
            // Whether the sidebar ends up showing it — or the app has to ask the user for access
            // first — is decided inside the app. With an app and a --wait that ask for it, `status`
            // (and, for `needsUser`, `waitingFor`) carries the app's own answer; otherwise this
            // stays exactly what it always reported.
            if let folder = folders.first {
                fields["folder"] = Open.folderFields(path: folder.path, result: folderStatus)
            }
            var lines = targets.map { target -> String in
                guard let line = target.line else { return "Opened \(target.url.path)" }
                return "Opened \(target.url.path) at line \(line)"
            }
            if let folder = folders.first {
                lines.append(Open.folderLine(path: folder.path, result: folderStatus))
            }
            output.report(fields, text: lines.joined(separator: "\n"))
            SkillHint.emitAfterSuccess(json: output.json)
        }

        /// Hands document URLs to the app. Tests set it, per task, so they never reach an
        /// installed MarsDawn; nil sends them through `NSWorkspace`.
        @TaskLocal static var opener: Opener?

        /// The opener in a struct, not a bare closure (see `OutputOptions.Sink`, #238).
        struct Opener: Sendable {
            let call: @MainActor @Sendable ([URL], URL, NSWorkspace.OpenConfiguration) async throws -> Void
            init(_ call: @escaping @MainActor @Sendable ([URL], URL, NSWorkspace.OpenConfiguration) async throws -> Void) {
                self.call = call
            }
        }

        /// The `"folder"` object in `--json`: always `path` and `requested: true`; `status` (and,
        /// for `needsUser`, `waitingFor`) only when `result` carries one. Shared by `run()` and by
        /// tests, so a test that checks the token never reaches this exercises the exact code
        /// that ships, not a copy of it.
        static func folderFields(path: String, result: FolderStatusRequest.Result?) -> [String: Any] {
            var fields: [String: Any] = ["path": path, "requested": true]
            if let status = result?.status {
                fields["status"] = status.rawValue
                if let waitingFor = result?.waitingFor {
                    fields["waitingFor"] = waitingFor.rawValue
                }
            }
            return fields
        }

        /// The matching text line for `folderFields`.
        static func folderLine(path: String, result: FolderStatusRequest.Result?) -> String {
            var line = "Asked MarsDawn to show \(path) in the sidebar"
            if let status = result?.status {
                line += " (\(status.rawValue)"
                if let waitingFor = result?.waitingFor {
                    line += ", waiting for \(waitingFor.rawValue)"
                }
                line += ")"
            }
            return line
        }
    }
}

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

        // MARK: --format png (kit #243)

        /// Where the PNG goes: `-o` as a file, or, when `-o` is a folder (or ends in `/`), the
        /// input's name with `.png` in it; without `-o`, beside the input. With several images,
        /// each is this name with `-1`, `-2`… before the extension (`numbered`).
        func pngDestination(for input: URL) -> URL {
            let name = input.deletingPathExtension().appendingPathExtension("png").lastPathComponent
            guard let output else { return input.deletingLastPathComponent().appendingPathComponent(name) }
            let url = URL(fileURLWithPath: (output as NSString).expandingTildeInPath).standardizedFileURL
            var isDirectory: ObjCBool = false
            if output.hasSuffix("/") || (FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
                return url.appendingPathComponent(name)
            }
            return url
        }

        /// `plan.png` → `plan-2.png`.
        static func numbered(_ url: URL, _ number: Int) -> URL {
            let ext = url.pathExtension
            let stem = url.deletingPathExtension().lastPathComponent
            return url.deletingLastPathComponent().appendingPathComponent("\(stem)-\(number)" + (ext.isEmpty ? "" : ".\(ext)"))
        }

        @MainActor
        func runPNG(inspect: ((PreviewWKWebView) async throws -> Void)? = nil) async throws {
            let input = try existingFile(file)
            let markdown: String
            do {
                markdown = try String(contentsOf: input, encoding: .utf8)
            } catch {
                throw CLIFailure(code: .inputNotFound, message: "Couldn’t read \(input.path) as UTF-8 text.")
            }

            // The theme: a theme.json, validated as `theme validate` does (invalid exits 1, before
            // anything is rendered), or a built-in one.
            let previewTheme: PreviewTheme
            var registry: ThemeRegistry?
            if let themeFile {
                let report = try ThemeInput.validate(path: themeFile)
                guard let validated = report.theme else {
                    ThemeInput.writeInvalid(report, json: options.json, write: OutputOptions.sink?.call ?? { print($0) })
                    throw ExitCode(1)
                }
                previewTheme = PreviewTheme(validated: validated)
                registry = ThemeRegistry(serving: [validated])
            } else {
                previewTheme = resolvedTheme()
            }

            // The lines to show.
            let lineCount = DocumentImageRenderer.lineCount(markdown)
            var range: ClosedRange<Int>?
            if let heading {
                guard let section = DocumentImageRenderer.headingLines(heading, markdown: markdown) else {
                    throw CLIFailure(.headingNotFound, message: "\(input.path) has no heading \"\(heading)\". Nothing was written.")
                }
                range = section
            } else if let lines {
                guard lines.lower <= lineCount else {
                    throw ValidationError("--lines starts at line \(lines.lower), but \(input.path) has \(lineCount) line\(lineCount == 1 ? "" : "s").")
                }
                range = lines.lower...min(lines.upper, lineCount)
            }

            let appearance = appearance ?? .light
            let width = width ?? DocumentImageRenderer.defaultWidth
            let result: DocumentImageRenderer.Result
            do {
                result = try await DocumentImageRenderer.render(
                    markdown: markdown,
                    theme: previewTheme,
                    registry: registry,
                    appearance: appearance,
                    width: width,
                    baseDirectory: input.deletingLastPathComponent(),
                    allowRemoteImages: allowRemoteImages,
                    softBreaksAsLineBreaks: breaks,
                    lines: range,
                    calloutTitles: .preferred(),
                    details: details,
                    inspect: inspect
                )
            } catch DocumentExporter.ExportError.inputTooLarge(let limit) {
                throw CLIFailure.inputTooLarge(input, limit: limit)
            } catch {
                throw CLIFailure(code: .exportFailed, message: "Export failed: \(error.localizedDescription)")
            }

            // Every destination is checked before any is written, so a refused one leaves none,
            // and they are written as one (kit #246), so a failure part-way leaves none either.
            let base = pngDestination(for: input)
            let images = result.images
            let destinations = images.count == 1 ? [base] : images.indices.map { Self.numbered(base, $0 + 1) }
            let checked = try destinations.map { try OutputFile.check($0.path, force: force, command: "export") }
            try OutputFile.writeAll(zip(images, checked).map { image, url -> (data: Data, url: URL) in (image.png, url) }, force: force)

            let warnings = Self.pngWarnings(diagramErrors: result.diagramErrors, oversizedBlocks: result.oversizedBlocks)
                + Self.staleImageWarnings(base: base.standardizedFileURL, imageCount: images.count)
            var text = zip(images, checked).map { image, url in
                "Exported \(url.path) (\(image.width)×\(image.height), lines \(image.firstLine)-\(image.lastLine))"
            }.joined(separator: "\n")
            for warning in warnings {
                let line = (warning["line"] as? Int).map { "line \($0): " } ?? ""
                text += "\nwarning: \(line)\(warning["message"] as? String ?? "")"
            }
            options.report(
                [
                    "format": "png",
                    "theme": previewTheme.id,
                    "appearance": appearance.rawValue,
                    "images": zip(images, checked).map { image, url -> [String: Any] in
                        ["path": url.path, "width": image.width, "height": image.height, "lines": "\(image.firstLine)-\(image.lastLine)"]
                    },
                    "warnings": warnings,
                ],
                text: text
            )
            SkillHint.emitAfterSuccess(json: options.json)
        }

        /// `--format png`'s warnings, in the JSON's shape: each `{kind, line?, message}`. A Mermaid
        /// error's line is the error's own line when Mermaid names one, else its fence's.
        static func pngWarnings(diagramErrors: [DocumentExporter.DiagramError], oversizedBlocks: [Int]) -> [[String: Any]] {
            diagramErrors.map { error -> [String: Any] in
                var entry: [String: Any] = ["kind": "mermaid_error", "message": "Mermaid diagram failed to render: \(error.message.trimmingCharacters(in: .whitespacesAndNewlines))"]
                if let line = error.line ?? error.fenceLine { entry["line"] = line }
                return entry
            } + oversizedBlocks.map { line -> [String: Any] in
                [
                    "kind": "oversized_block", "line": line,
                    "message": "The block on line \(line) is taller than \(DocumentImageRenderer.maxHeight) pixels; its image is as tall as it is.",
                ]
            }
        }

        /// Images an earlier export to the same name left beside this run's (kit #246): after a
        /// run that wrote `plan-1.png`…`plan-5.png`, one that writes three would leave
        /// `plan-4.png` and `plan-5.png` there, read as part of the new set, and one that writes
        /// `plan.png` would leave all five. Those are `base` itself when this run wrote numbered
        /// images, and the numbered names after the last one this run wrote (from `-1` when it
        /// wrote `base` alone), counted up only while each is there, so an unrelated
        /// `plan-2024.png` beside them is never taken for one. Only a regular file (lstat; never a
        /// symlink) that is a PNG counts: `-o notes.md` must never take the input `notes.md` for
        /// an image. Each is a `stale_image` warning and is never removed, with or without
        /// `--force`: a name and a PNG signature can't prove a file came from an earlier export, so
        /// it may be the user's own. `--force` only replaces this run's own destinations. Call it
        /// after this run's images are written.
        static func staleImageWarnings(base: URL, imageCount: Int) -> [[String: Any]] {
            var stale: [URL] = []
            if imageCount > 1, isPNGFile(base) { stale.append(base) }
            var number = imageCount > 1 ? imageCount + 1 : 1
            while isPNGFile(numbered(base, number)) {
                stale.append(numbered(base, number))
                number += 1
            }
            return stale.map { url -> [String: Any] in
                ["kind": "stale_image", "message": "\(url.path) may be left from an earlier export and isn’t part of this one; it was left as it is."]
            }
        }

        /// A regular file (not a symlink, which is never opened) that starts with PNG's signature.
        static func isPNGFile(_ url: URL) -> Bool {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var after = stat()
            guard fstat(fd, &after) == 0, after.st_mode & S_IFMT == S_IFREG else { return false }
            var bytes = [UInt8](repeating: 0, count: 8)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 8) }
            return count == 8 && bytes == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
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

extension ThemePreviewRenderer.Appearance: ExpressibleByArgument {}

/// `theme preview -o` refused a path it will not write to (kit #139): a usage error like
/// `SkillInstallFailure`, exit 64, with its own machine-readable kind for `--json`.
struct OutputPathFailure: Error, CustomStringConvertible {
    enum Kind: String, CaseIterable {
        /// The folder the file would go in isn't there (or isn't a folder).
        case folderMissing = "output_folder_missing"
        /// A symlink is at the path. Never followed and never replaced, `--force` included.
        case symlink = "output_symlink"
        /// Something that isn't a regular file (a folder, a FIFO, a device) is at the path.
        case notAFile = "output_not_a_file"
    }

    let kind: Kind
    let message: String
    var description: String { message }
    static let exitCode: Int32 = 64
}

/// Where `theme preview` and `export --format png` write (kit #139, #243): only a regular file, in a folder that exists, never
/// through a symlink. The bytes go to a new file made with `O_CREAT | O_EXCL | O_NOFOLLOW` beside
/// the destination, which is then renamed over it -- `rename` replaces the directory entry and
/// never follows a link there, and without `--force` the rename is exclusive (`RENAME_EXCL`), so
/// a file that appears in the meantime is not replaced either. Several files written together
/// (`writeAll`) are all staged before any is renamed (kit #246).
enum OutputFile {
    static func check(_ path: String, force: Bool, command: String = "theme preview") throws -> URL {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        let folder = url.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard !url.lastPathComponent.isEmpty, url.path != "/",
              FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue
        else {
            throw OutputPathFailure(kind: .folderMissing, message: "The folder for \(url.path) doesn't exist. Create it first; \(command) doesn't.")
        }
        var info = stat()
        if lstat(url.path, &info) == 0 {
            switch info.st_mode & S_IFMT {
            case S_IFLNK:
                throw OutputPathFailure(kind: .symlink, message: "\(url.path) is a symlink. \(command) never writes through one; name the file itself.")
            case S_IFREG:
                if !force { throw CLIFailure(code: .outputExists, message: "\(url.path) already exists. Pass --force to replace it.") }
            default:
                throw OutputPathFailure(kind: .notAFile, message: "\(url.path) is not a regular file.")
            }
        }
        return url
    }

    static func write(_ data: Data, to url: URL, force: Bool) throws {
        let temporary = try stage(data, beside: url)
        try commit(temporary, to: url, force: force)
    }

    /// Writes several files as one (kit #246), for `export --format png`'s numbered images: a
    /// failure part-way leaves none of this run's files behind, where writing them one by one
    /// left `plan-1.png` and `plan-2.png` beside nothing after a failed `plan-3.png`. Every item
    /// is first staged in its own temporary file (as `write` does); if one can't be, every
    /// temporary of this run is removed and nothing has been renamed. Only when all are staged are
    /// they renamed into place, each as `write` would (`RENAME_EXCL` without `force`). If a rename
    /// fails, the destinations this run already created (those that weren't there before) are
    /// removed and the remaining temporaries too; a file `--force` already replaced can't be put
    /// back. `failStaging` is for tests: it makes staging the item at that index (from 0) fail.
    static func writeAll(_ items: [(data: Data, url: URL)], force: Bool, failStaging: ((Int) -> Bool)? = nil) throws {
        var staged: [URL] = []
        for (index, item) in items.enumerated() {
            do {
                if failStaging?(index) == true {
                    throw CLIFailure(code: .exportFailed, message: "Couldn’t write beside \(item.url.path).")
                }
                staged.append(try stage(item.data, beside: item.url))
            } catch {
                for temporary in staged { unlink(temporary.path) }
                throw error
            }
        }
        var created: [URL] = []
        for (index, item) in items.enumerated() {
            var info = stat()
            let existed = lstat(item.url.path, &info) == 0
            do {
                try commit(staged[index], to: item.url, force: force)
            } catch {
                // Only a regular file is removed: a symlink put there since is someone else's.
                for url in created {
                    var current = stat()
                    if lstat(url.path, &current) == 0, current.st_mode & S_IFMT == S_IFREG { unlink(url.path) }
                }
                for temporary in staged[(index + 1)...] { unlink(temporary.path) }
                throw error
            }
            if !existed { created.append(item.url) }
        }
    }

    /// Writes `data` to a new temporary file beside `url` (`.name.UUID.tmp`, made with
    /// `O_CREAT | O_EXCL | O_NOFOLLOW`) and returns it. On failure nothing is left.
    private static func stage(_ data: Data, beside url: URL) throws -> URL {
        let folder = url.deletingLastPathComponent()
        let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw CLIFailure(code: .exportFailed, message: "Couldn’t write beside \(url.path).")
        }
        var written = 0
        let ok = data.withUnsafeBytes { raw -> Bool in
            while written < raw.count {
                guard let base = raw.baseAddress else { preconditionFailure("A buffer with bytes left to write has a base address") }
                let count = Darwin.write(fd, base + written, raw.count - written)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += count
            }
            return true
        }
        close(fd)
        guard ok else {
            unlink(temporary.path)
            throw CLIFailure(code: .exportFailed, message: "Couldn’t write beside \(url.path).")
        }
        return temporary
    }

    /// Renames a staged `temporary` over `url`, exclusively without `force`. On failure the
    /// temporary is removed.
    private static func commit(_ temporary: URL, to url: URL, force: Bool) throws {
        let renamed = force
            ? rename(temporary.path, url.path)
            : renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL))
        guard renamed == 0 else {
            let error = errno
            unlink(temporary.path)
            if error == EEXIST { throw CLIFailure(code: .outputExists, message: "\(url.path) already exists. Pass --force to replace it.") }
            throw CLIFailure(code: .exportFailed, message: "Couldn’t write \(url.path).")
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
