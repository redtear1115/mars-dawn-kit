#if os(macOS)
import AppKit
import ArgumentParser
import MarsDawnKit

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
#endif
