#if os(macOS)
import Foundation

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
#endif
