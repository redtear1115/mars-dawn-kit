#if os(macOS)
import ArgumentParser
import Foundation
import MarsDawnExport
import MarsDawnKit

extension MarsDawnCommand.Export {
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
#endif
