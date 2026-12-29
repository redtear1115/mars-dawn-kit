#if os(macOS)
import ArgumentParser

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
#endif
