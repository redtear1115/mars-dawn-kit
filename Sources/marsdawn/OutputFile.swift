#if os(macOS)
import Foundation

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
#endif
