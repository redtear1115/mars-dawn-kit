# Contributing

MarsDawnKit is the rendering core, PDF export and the `marsdawn` command-line tool: the Markdown-to-HTML renderer, preview themes, paginated PDF export and the CLI built on top of them. This is the right repo for bugs and changes in any of those.

This project follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## What goes elsewhere

- Feedback about the MarsDawn Mac app itself (not the renderer or the CLI): [mars-dawn-website/discussions](https://github.com/redtear1115/mars-dawn-website/discussions).
- Problems installing `marsdawn` through Homebrew, or with the formula or bottles: the [homebrew-tap](https://github.com/redtear1115/homebrew-tap) repo. The tap's formula version is bumped from this repo's releases; it is not the place to report a rendering or CLI bug.

## Build and test

Requires Xcode 26 or later (the package uses swift-tools 6.2).

```sh
swift build
swift test
```

On a machine with only a few cores, add `--no-parallel`. CI runs the suites serially (`.github/workflows/ci.yml`), because on its 3-CPU runners the WebKit suites time out waiting for their pages when every suite runs at once, and the timing-budget tests miss their budgets.

What CI runs on macOS 26:

- **debug:** `swift build --build-tests`, then `.github/scripts/test-shards.py` splits the suites into three shards from the `swift test --list-tests` output. The planner balances them using the measured times in `.github/test-shards/weights.txt` and also includes suites without a recorded time. Each shard runs its suites serially with `--no-parallel`. The PDF corpus runs in a process of its own on one shard, because its long exports raise the process's peak memory. The CLI export check runs on shard 1. The required check `test (macos-26)` is green only when all three shards and the release pass are green. To prove that the shards together cover every test, run `swift test --list-tests > all-tests.txt` and then `python3 .github/scripts/test-shards.py check --list all-tests.txt --shards 3 --weights .github/test-shards/weights.txt --own-process '^MarsDawnExportTests\.PDFCorpus'`. The planner supports only flat swift-testing suites (`Module.Suite/test()`), and the plan step fails with an explanation for XCTest, nested suites and file-level `@Test` functions, so put new tests in a flat `@Suite`. Run the planner's own tests with `python3 .github/scripts/test-shards-test.py`, which the lint workflow also runs.
- **release:** `swift test -c release --no-parallel`. On a pull request only the configuration-sensitive suites run in release; pushes to `main` and tags run every suite except the Unicode scalar sweeps, which run in debug only. If you are touching anything platform-sensitive, it is worth running `swift test -c release` locally too.
- **ios:** `xcodebuild -scheme MarsDawnKit -destination 'generic/platform=iOS' build`, then the PDF golden comparison (see below).
- **CLI export smoke test:** exports a few documents through the built `marsdawn` and checks the output.
- **SwiftLint:** `.github/workflows/lint.yml`, with the rules in `.swiftlint.yml`.

Two things that have caught people out when writing tests here:

- **Don't compare exported PDFs byte for byte.** Two exports of the same document differ only in `/CreationDate`, `/ModDate` and the `/ID` derived from them, which have one-second resolution. Exports within the same second are byte-identical and exports a second apart are not, so a byte comparison passes or fails depending on timing. Compare the page count, the extracted text and the rendered pages instead.
- **Resolve symlinks on both sides when comparing file URLs.** `FileManager.temporaryDirectory` hands back `/var/folders/...` while enumeration reports `/private/var/folders/...`, so a test that compares a hand-built URL against one the file system produced passes under the signed, sandboxed test host (whose temporary directory is inside the app container) and fails with `CODE_SIGNING_ALLOWED=NO`. `resolvingSymlinksInPath()` maps both back to `/var/...`, so it has to be applied to both sides; resolving only one still fails.

### The PDF export golden corpus

`swift test --filter PDFCorpus` runs the PDF export golden corpus. It exists so export can't silently lose content, its page count can't silently become unstable, and it can't silently diverge from the preview.

Each fixture in `Tests/MarsDawnExportTests/Corpus/<name>/` (`document.md` plus `expect.json`; `long`, `boundary-under` and `boundary-over` are generated in code) is exported through the same `DocumentExporter` the app and `marsdawn export` use, then checked in five tiers:

1. Every expected marker, placeholder and diagram/image count is present, so nothing disappears silently. The printed page is also laid out for print, and any word of three or more letters or digits it shows that is missing from the PDF's text fails.
2. Every page has ink: no blank page, trailing or otherwise.
3. A second export in the same run gives the same page count and text.
4. Each page's text lines and their boxes match a committed golden recorded on a specific macOS build (see "Goldens" below).
5. The HTML the exporter pushed matches what `MarkdownRenderer` gives the preview for the same document (`MarkdownRenderer.Options.preview(baseDirectory:)`), so the two can't quietly drift apart.

A marker matches when it's a substring of the page text after both sides are NFKC-normalised and have all Unicode whitespace removed, so line wraps and compatibility ideographs can't hide a missing marker. `boundary-under` and `boundary-over` sit either side of the renderer's node budget; a binary search finds the boundary at test time, so they follow `ParseLimits.defaultMaxNodes`. The Mermaid diagram types have their own corpus (`MermaidCorpusTests`); the PDF corpus has one mixed document with a diagram.

#### Goldens

- **Where:** `Tests/MarsDawnExportTests/Goldens/macos-<major>/<name>.txt`, one folder per macOS major version. macOS 26 and 27 each compare with their own folder, with no fallback. Each file's first line names the OS build and WebKit version it was recorded on.
- **What a golden is:** each page's text lines with their boxes (`minX minY maxX maxY | text`, whole points from the page's bottom left), written sorted by text. A page is a multiset of lines, so the order PDFKit extracts them in doesn't matter, but a line that moves, or text that appears, disappears or repeats, does. Text and how often each text occurs must match exactly; each coordinate may differ by 1 pt.
- **When it runs:** only with `MARSDAWN_PDF_GOLDENS=1`, which CI sets in the `ios` job's "Compare the PDF corpus's text with its goldens" step. Without it, `golden` shows as skipped. A missing golden for the current major fails with its path and recording command.
- **Minor OS updates** compare for real: matching lines pass even when the builds differ, and mismatches show the changed lines plus both the recorded and current OS builds. An unreadable header still fails.
- **macOS 26:** to re-record, run the "Record PDF goldens" GitHub Actions workflow (`workflow_dispatch`, `macos-26`) and unpack its `pdf-goldens` artifact into `Goldens/`. The artifact holds the `macos-26/` folder itself. CI only compares macOS 26.
- **macOS 27:** GitHub has no `macos-27` runner, so macOS 27's goldens are recorded and compared by hand on a Mac running it, and a change that breaks them doesn't turn CI red. If a change alters PDF output, update both golden sets (`macos-26` and `macos-27`): re-record, and then compare `macos-27` on a Mac running macOS 27.
- **Commands:** record with `MARSDAWN_PDF_GOLDENS=1 MARSDAWN_UPDATE_GOLDENS=1 swift test --no-parallel --filter PDFCorpus/golden`, and compare with the same command without `MARSDAWN_UPDATE_GOLDENS=1`. Recording creates the current major's folder.

## Issues and pull requests

A good issue says what you expected, what happened, and how to reproduce it. A Markdown snippet that triggers the bug is worth more than a description of one.

Keep pull requests small and focused on one change. Describe what changed and why, not just what. CI (see "Build and test") has to be green; a PR that doesn't build or test cleanly won't be reviewed.

Version bumps and tagging are covered in [RELEASING.md](RELEASING.md). You don't need to touch `Sources/marsdawn/Version.swift` unless you are cutting a release.

## Security

Please report vulnerabilities as described in [SECURITY.md](SECURITY.md), not in a public issue.

## License

By contributing, you agree that your contribution is licensed under this repository's Apache-2.0 license (see [LICENSE](LICENSE)), on the same inbound = outbound basis as the rest of the project. Bundled third-party code (Mermaid, highlight.js, KaTeX, js-yaml) keeps its own license; see [NOTICE](NOTICE) and don't add new bundled dependencies without updating it.
