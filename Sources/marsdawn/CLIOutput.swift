#if os(macOS)
import ArgumentParser
import Foundation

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
#endif
