# MarsDawnKit

The rendering core of [MarsDawn](https://marsdawn.southern-light.dev), a Markdown editor for the Mac, plus the free `marsdawn` command-line tool.

| Product | Platforms | What it does |
|---|---|---|
| `MarsDawnKit` | macOS 26, iOS 17 | Markdown → HTML renderer, preview page (Mermaid diagrams, code highlighting, KaTeX math, GitHub alerts, Obsidian foldable `[!note]-` callouts, HackMD `:::` callouts and spoilers), preview themes |
| `MarsDawnExport` | macOS 26 | Paginated PDF export of the preview, the same exporter the app uses |
| `marsdawn` | macOS 26 | Command-line tool: open documents in MarsDawn, export them to PDF |

## Build and test

Requires Xcode 26 or later (the package uses swift-tools 6.2).

```sh
swift build
swift test
```

On a machine with only a few cores, add `--no-parallel`. CI runs `swift test --no-parallel` and
`swift test -c release --no-parallel` (`.github/workflows/ci.yml`), because on its 3-CPU runners the
WebKit suites time out waiting for their pages when every suite runs at once, and the timing-budget
tests miss their budgets.

Two things that have caught people out when writing tests here:

- **Don't compare exported PDFs byte for byte.** Two exports of the same document differ only in `/CreationDate`, `/ModDate` and the `/ID` derived from them, which have one-second resolution. Exports within the same second are byte-identical and exports a second apart are not, so a byte comparison passes or fails depending on timing. Compare the page count, the extracted text and the rendered pages instead.
- **Resolve symlinks on both sides when comparing file URLs.** `FileManager.temporaryDirectory` hands back `/var/folders/…` while enumeration reports `/private/var/folders/…`, so a test that compares a hand-built URL against one the file system produced passes under the signed, sandboxed test host (whose temporary directory is inside the app container) and fails with `CODE_SIGNING_ALLOWED=NO`. `resolvingSymlinksInPath()` maps both back to `/var/…`, so it has to be applied to both sides; resolving only one still fails.

### The PDF export golden corpus

`swift test --filter PDFCorpus` runs the PDF export golden corpus (redtear1115/mars-dawn#2), which exists so export can't silently lose content, its page count can't silently become unstable, and it can't silently diverge from the preview. Each fixture in `Tests/MarsDawnExportTests/Corpus/<name>/` (`document.md` + `expect.json`, plus `long` and `boundary-under`/`boundary-over`, which are generated in code) is exported through the same `DocumentExporter` the app and `marsdawn export` use, then checked in five tiers:

1. Every expected marker, placeholder and diagram/image count is present, so nothing disappears silently. The printed page is also laid out for print, and any word of three or more letters or digits it shows that is missing from the PDF's text fails.
2. Every page has ink: no blank page, trailing or otherwise.
3. A second export in the same run gives the same page count and text.
4. Each page's text lines and their boxes match a committed golden recorded on a specific macOS build (below).
5. The HTML the exporter pushed matches what `MarkdownRenderer` gives the preview for the same document (`MarkdownRenderer.Options.preview(baseDirectory:)`), so the two can't quietly drift apart.

A marker matches when it's a substring of the page text after both sides are NFKC-normalised and have all Unicode whitespace removed, so line wraps and compatibility ideographs can't hide a missing marker. `boundary-under` and `boundary-over` sit either side of the renderer's node budget; a binary search finds the boundary at test time, so they follow `ParseLimits.defaultMaxNodes`. The Mermaid diagram types have their own corpus (`MermaidCorpusTests`); the PDF corpus has one mixed document with a diagram.

The golden files (tier 4, `Tests/MarsDawnExportTests/Goldens/macos-<major>/<name>.txt`) are per macOS major version: macOS 26 and 27 each compare with their own folder, with no fallback. Each file's first line names the OS build and WebKit version it was recorded on. A golden is each page's text lines with their boxes (`minX minY maxX maxY | text`, whole points from the page's bottom left), written sorted by text: a page is a multiset of lines, so the order PDFKit extracts them in doesn't matter, but a line that moves, or text that appears, disappears or repeats, does. Text and how often each text occurs must match exactly; each coordinate may differ by 1 pt. That tier only runs with `MARSDAWN_PDF_GOLDENS=1` (the `pdf-goldens` CI job); without it `golden` shows as skipped. A missing golden for the current major fails with its path and recording command. Minor OS updates compare for real: matching lines pass even when the builds differ, and mismatches show the changed lines plus both the recorded and current OS builds. An unreadable header still fails. To re-record macOS 26, run the "Record PDF goldens" GitHub Actions workflow (`workflow_dispatch`, `macos-26`) and unpack its `pdf-goldens` artifact into `Goldens/`: the artifact holds the `macos-26/` folder itself. CI only compares macOS 26. GitHub has no `macos-27` runner, so macOS 27's goldens are recorded and compared by hand on a Mac running it, and a change that breaks them doesn't turn CI red. If a change alters PDF output, update both golden sets (`macos-26` and `macos-27`). Re-record and then compare `macos-27` on a Mac running macOS 27. Record with `MARSDAWN_PDF_GOLDENS=1 MARSDAWN_UPDATE_GOLDENS=1 swift test --no-parallel --filter PDFCorpus/golden`, and compare with the same command without `MARSDAWN_UPDATE_GOLDENS=1`. Recording creates the current major's folder.

## Command line

Install it with Homebrew: `brew tap redtear1115/tap && brew install marsdawn`.
Using a coding agent? `marsdawn skill --install` adds it for Claude Code, matched to the version
you have installed.

```sh
swift run marsdawn open notes.md
swift run marsdawn open notes.md:120
swift run marsdawn open .
swift run marsdawn open notes.md --folder .
swift run marsdawn export notes.md -o notes.pdf --theme classic --paper a4
```

- `open <paths…> [--line N] [--folder DIR] [--background] [--wait N] [--json]` opens files in the MarsDawn app, and folders in its sidebar.
  - **It needs the MarsDawn app, from the [Mac App Store](https://apps.apple.com/app/id6812925073).** Without the app, `open` exits with code 3. `export` needs no app.
  - A file argument can name a line: `notes.md:120` lands on line 120, and a column after it (`notes.md:120:8`) is accepted and ignored. An argument that names a file which exists is always the whole filename, so a file called `weird:12` still opens as itself.
  - `--line N` says the same thing for a single file, and is the way to ask for a line on a path that itself ends in a colon and digits. With more than one file it is a usage error.
  - Lines run from 1 to 999999999. Anything else is a usage error, and nothing is sent.
  - The line travels inside the same open-documents Apple Event that carries the files, so it arrives whether MarsDawn is already running or not. `open` never uses a URL: the app handles `marsdawn://open?path=…&line=N` links from version 1.0.0, but only for Markdown files inside folders already open in its sidebar, because a link can't carry the permission to read a file and this event can.
  - A **folder** argument opens in the window's sidebar instead of as a document: `marsdawn open .` shows the current directory. `--folder DIR` does the same alongside files, so `marsdawn open notes.md --folder .` opens the document and shows its project.
  - A MarsDawn window's sidebar shows **one** folder, so naming two is a usage error, and so is `--folder` twice, even for the same folder. Naming the same folder as an argument and again with `--folder` is not: it's one folder.
  - There is no `-a`. VS Code's `-a` adds a second root to a window; MarsDawn has one folder per window, so `--folder` sets that folder rather than adding to it. Passing `-a` fails with a message saying so.
  - `--line` needs a file. A folder has no line to land on, so asking for one is a usage error.
  - **Folders need an app that can take them.** A folder argument or `--folder DIR` asks MarsDawn to show that folder in the window's sidebar, but only an app that declares it can (`MarsDawnOpensFolders` in its Info.plist) is sent one. MarsDawn 1.0.0, the App Store release, does. With an app that doesn't, `open` refuses folders before sending anything and exits 6, and files on their own open as usual. The usage rules still apply: one folder, `--line` needs a file, and there is no `-a`.
  - **An app that also reports back tells you what happened to the folder.** With an app that declares `MarsDawnReportsFolderStatus` in its Info.plist, and `--wait` greater than 0, `open --folder` waits for the app's own answer instead of only reporting that it asked. `--wait N` sets how long to wait, in seconds, `0`–`30` (default `2`); a value ArgumentParser can parse as a number but outside that range is a usage error, exit `64`, with `error: "wait_out_of_range"` in `--json`. Write a negative value as `--wait=-1`, not `--wait -1`: with a space, ArgumentParser reads it as another flag and gives its own plain usage error instead — still exit `64`, but no `wait_out_of_range`; a value too large to be a number at all gets the same plain error. `--wait 0`, or an app that doesn't report back, skips waiting entirely and sends exactly what `open --folder` always has — no extra network or Apple Event traffic, byte-identical to before this existed.
  - `--background` opens without bringing MarsDawn to the front, for an agent that opens files while you work elsewhere. Without it, MarsDawn comes to the front, as before. The `--json` result is the same either way.
  - `--json` prints `ok`, `app` and `opened`: one object per file, `{"path": …}`, carrying `"line"` when one was asked for. With an app that takes folders, a folder adds `"folder": {"path": …, "requested": true}` — **`requested`, not `attached`**: whether the sidebar ends up showing it, or the app has to ask you for access first, is decided inside the app. With an app that reports back and a `--wait` that asks for it, the same object also carries `"status"` (`"attached"`, `"needsUser"`, `"declined"`, `"failed"`, `"attachedDifferentFolder"`, `"full"`, `"unavailable"` or `"unknown"`) once the wait ends, and, only alongside `"needsUser"`, `"waitingFor"` (`"confirmation"` or `"folderChoice"`).
- `export <file> [-o out.pdf] [--theme dawn|classic|modern|vivid] [--paper a4|letter] [--allow-remote-images] [--breaks] [--layout document|handbook|handout] [--details expand|as-written] [--toc-title <text>] [--force] [--json]` renders a PDF without opening a window.
  - `--breaks` renders every newline inside a paragraph as a line break, as HackMD does. Without it a newline is a space, as CommonMark has it, except between two CJK characters (Han, kana, CJK punctuation and fullwidth forms; not Korean, which spaces its words), where nothing is emitted so the lines read as one. A newline between a CJK and a Latin character keeps its space. The `--json` result is the same either way.
  - The theme defaults to `$MARSDAWN_THEME`, then `dawn`.
  - `--layout document|handbook|handout` (default `document`; `manual`, the 0.7.1 name, still works but is deprecated) picks the page layout. Without `--layout`, a front-matter line `layout: handbook`, `handout` or `standard` picks it (another value is ignored); `--layout` wins. `handbook` is the app's Handbook layout: wider margins with a 25 mm binding side, every top-level heading on a new page, a table of contents of the level 1 and 2 headings, "n / N" page numbers and PDF bookmarks, and a cover when the front matter has a `title` (it also shows `subtitle`, `version`, `date`, `author` and `logo`). `handout` leaves a blank notes column on the right of every page (a table too wide for the body may run into it), with the front matter's `title` (or the file name) and `date` at the top of page 1 and a "file name · date · n / N" footer; without a front-matter `date` it is the day of the export. `<!--BREAK-->` on a line of its own starts a new page in every layout. The `--json` result does not report the layout.
  - `--details expand|as-written` (default `expand`) decides what happens to collapsible blocks: `<details>`, and `:::spoiler` and foldable callouts (`> [!note]-`), which render as `<details>`. `expand` prints every one open, as export always has. `as-written` prints only the ones written open (`<details open>`, `:::spoiler {state="open"}`, `> [!tip]+`) and the others as their summary alone; in an exclusive group (`<details name="…">`) only the first open member is open, as in the preview. Either way a summary prints as a bold line with no disclosure triangle, in every layout, and front matter stays out. The Handbook's contents leave out headings inside a block that doesn't print. With `--format png` it applies too: `expand` opens every block, `as-written` leaves them as the preview first shows them. The `--json` result does not report it. In the library this is `DetailsMode` (`.expand`, `.asWritten`), the `details:` parameter of `DocumentExporter.exportPDF`/`run…`. Printing the preview page itself (⌘P in the app) also prints the content of a block the reader collapsed.
  - `--toc-title <text>` sets the Handbook layout's contents heading (default `Contents`); the document layout ignores it.
  - Existing files are only overwritten with `--force`.
  - `--json` prints `ok`, `output`, `pages`, `diagramErrors` and `diagramErrorDetails` (the same
    failures as `diagramErrors`, in the same order, each as `{message, fenceLine, line}`:
    `fenceLine` is the diagram's own fence line, present whenever known; `line` is the error's own
    line — `fenceLine` plus Mermaid's line number from its message — present only when Mermaid's
    message names one, which not every error does).
  - It renders on its own: the MarsDawn app does not have to be installed. Only `open` needs the app.
- `export <file> --format png [-o out.png | folder] [--theme <name> | --theme-file theme.json] [--appearance light|dark] [--width N] [--lines a-b | --heading <text>] [--allow-remote-images] [--breaks] [--force] [--json]`
  renders the document as the preview shows it, one continuous page, to PNG, so an agent can check
  its tables, diagrams, math and images (kit #243). Without `--format` (or with `--format pdf`),
  `export` writes the PDF exactly as before, and the PNG-only options are a usage error there.
  - The page is `--width` pixels wide (`600`–`2000`, default `1200`), in the light palette unless
    `--appearance dark`. `--theme-file` is validated as `theme validate` does; an invalid one exits
    `1` and nothing is written.
  - `--lines a-b` renders only the top-level blocks that overlap those lines, whole;
    `--heading <text>` only the section under the first heading with that text (case and runs of
    spaces ignored), up to the next heading of the same or a higher level. A heading that isn't
    there exits `2` with `error: "heading_not_found"`.
  - A page taller than `8000` pixels is cut into several images, `<out>-1.png`, `<out>-2.png`…, each
    cut between two top-level blocks — never inside a table, code block or diagram, and after a
    heading only when nothing else fits. A single block taller than `8000` gets an image of its own,
    as tall as it is, and an `oversized_block` warning.
  - `-o` follows `theme preview`'s rules (a regular file in a folder that exists; never a symlink;
    `--force` to replace); `-o <folder>` writes `<folder>/<input>.png`. Every image's path is checked
    before any is written.
  - `--json` prints `ok`, `format` (`"png"`), `theme`, `appearance`, `images` (each `{path, width,
    height, lines}`, `lines` like `"1-212"`) and `warnings` (each `{kind, line, message}`;
    `mermaid_error` with the error's line, or its fence's, and `oversized_block`).
- `theme validate <file> [--require-complete] [--json]` checks a `theme.json` against every rule
  a MarsDawn theme must meet, the same validator the app uses: exit `0` valid, `1` invalid (each
  problem listed with its rule id; under `issues` in `--json`). Only a regular file of at most
  16 KB is read: a symlink, a folder, a FIFO or a device is refused without being opened.
  `--require-complete` also requires the syntax and diagram colours, as a published theme must have.
- `theme css <file> [--json]` prints the CSS the preview serves for a valid theme, byte for byte:
  its palette block (`:root[data-theme="<id>"]` light variables, and the dark ones under
  `prefers-color-scheme: dark`), then its generated style rules, all scoped to its id. `--json`
  prints `{"ok": true, "id", "variables", "rules"}`: `variables` is the theme's block of the served
  `themes.css`, `rules` its part of the rules spliced into `preview.css` (empty for a theme with no
  style options), each exactly as served. The file is read and validated exactly as `theme validate`
  does, and an invalid one gets the same output and exit code `1`.
- `theme preview <file> --appearance light|dark -o out.png [--width N] [--force] [--json]` renders
  the kit's fixed sample document (headings, lists, a quote, a table, code, a Mermaid diagram, math
  and a rule) with a theme to a PNG, offscreen, through the same WebKit page `export` uses, with web
  content off: it loads nothing from the network.
  - The theme is validated first, exactly as `theme validate` does; an invalid one exits `1` and
    nothing is written.
  - The PNG is `--width` pixels wide (`600`–`2000`, default `1200`) and as tall as the sample, at
    most `8000`.
  - `-o` must name a file in a folder that exists. A symlink there is never followed or replaced,
    and anything else that isn't a regular file is refused, `--force` included (exit `64`,
    `output_symlink`, `output_not_a_file` or `output_folder_missing` in `--json`). An existing file
    is only replaced with `--force` (otherwise exit `4`).
  - `--json` prints `ok`, `output`, `id`, `appearance`, `width` and `height`.
- `skill [--install] [--dir PATH] [--force] [--stub] [--json]` prints the agent skill (`SKILL.md`) that
  matches this version of `marsdawn` — the same text as [skill/SKILL.md](skill/SKILL.md), never one
  describing an option the installed CLI lacks.
  - Plain `marsdawn skill` prints it to stdout, unchanged by any of the flags below.
  - `--install` writes it to `~/.claude/skills/marsdawn/SKILL.md` instead, creating the folder if
    it doesn't exist. A byte-identical file already there is left alone and reported as unchanged.
    A different one is only replaced with `--force`, so a local edit to the skill is never
    overwritten silently — without `--force` it exits `64` and says what's there and how to
    replace it (`error: "skill_differs"` in `--json`). Refuses the same way, `error:
    "skill_unsafe_symlink"`, if the target path is a symlink pointing outside the folder it's
    meant to stay in. If the folder can't be created or the file can't be written or renamed into
    place, it exits `7` (`error: "skill_install_failed"` in `--json`); an existing `SKILL.md` is
    left as it was.
  - `--dir PATH` installs to `PATH/SKILL.md` instead of `~/.claude/skills/marsdawn/SKILL.md`, for
    another agent's skill folder. Only applies with `--install`.
  - `--json` (only with `--install`) prints `ok`, `path` and `action`
    (`"installed"`, `"unchanged"` or `"replaced"`).
  - `--stub` prints or installs a short stub instead of the full skill: the same `name` and
    `description`, a `marsdawn-stub` key in the front matter, and one instruction to run
    `marsdawn skill`. The agent then reads the skill from whichever `marsdawn` is installed, so a
    `brew upgrade` never leaves it out of date. `marsdawn skill --install --stub` installs it;
    switching between the stub and the full skill needs `--force`, like any differing file.
- After a successful `export` or `open` (not with `--json`), when stderr is a terminal and
  `~/.claude/skills/marsdawn/SKILL.md` is missing or differs from this version's skill, `marsdawn`
  prints one `Tip:` line on **stderr** pointing at `marsdawn skill --install`. This version's stub
  counts as up to date; an older or locally edited stub that differs gets a tip pointing at
  `marsdawn skill --install --stub --force` and warning that it replaces local edits. It shows once per
  `marsdawn` version and state, remembered in `~/Library/Caches/marsdawn/skill-hint`; stdout and
  `--json` output never change. Set `MARSDAWN_NO_SKILL_HINT=1` to turn it off.
- `--version` prints the release number and nothing else, so a package manager can compare it against its own. Bumping it is part of cutting a release; see [RELEASING.md](RELEASING.md).
- `--generate-completion-script bash|zsh|fish` writes a shell completion script to stdout.
- Exit codes: 1 invalid theme (`theme` commands and `export --theme-file` only), 2 input not found (or `heading_not_found` from `export --format png --heading`), 3 MarsDawn not installed (`open` only), 4 output exists, 5 export failed, 6 this MarsDawn can't take a folder (`open` only), 7 `skill --install` couldn't write the skill (`skill_install_failed`), 64 usage error (including `skill --install`'s `skill_differs` and `skill_unsafe_symlink`, `skill_target_not_a_file` (refused even with `--force`) and `skill_unreadable` (refused without `--force`), `open --wait`'s `wait_out_of_range`, and `theme preview`'s and `export --format png`'s `output_folder_missing`, `output_symlink` and `output_not_a_file`).
- `MARSDAWN_APP_PATH` overrides where the tool looks for the MarsDawn app. It exists for testing, so
  it's only honoured for a bundle whose `CFBundleIdentifier` is `dev.southern-light.marsdawn` or
  starts with `dev.southern-light.marsdawn.` (a throwaway verification copy); anything else is
  refused with exit code 3, and every use prints a notice on stderr.

## Use as a package

```swift
.package(url: "https://github.com/redtear1115/mars-dawn-kit.git", exact: "0.7.10"),
```

### Checking a theme before installing it

`ThemeValidation.validate(data:)` checks the bytes of a `theme.json` the way
`ThemeRegistry.loadInstalled` will: the size cap (`ThemeValidation.maxFileBytes`), every rule
`marsdawn theme validate` applies, and the built-in ids, which an installed theme may not use
(rule `id.reserved`). It only reads the bytes: no file, registry or stylesheet changes.

```swift
let result = ThemeValidation.validate(data: downloaded)
if let id = result.themeID {
    // install as <themes folder>/<id>/theme.json
} else {
    // result.issues: stable `rule` ids (schema.version, contrast.pair, …), a JSON `path`,
    // and an English `message` for logs; show the user text keyed by `rule`.
}
```

Rules that depend on the rest of the themes folder or on the host's lists aren't known from one
file and aren't checked here. These are the folder name, two folders claiming one id, revoked ids
and authors, and the install limit. `loadInstalled` still applies them.

## License

Apache-2.0; see [LICENSE](LICENSE). Bundled Mermaid (MIT), highlight.js (BSD-3-Clause) and KaTeX (MIT) keep their own licenses; see [NOTICE](NOTICE).

Security issues: see [SECURITY.md](SECURITY.md).
