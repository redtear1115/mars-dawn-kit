#if os(macOS)
import AppKit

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
#endif
