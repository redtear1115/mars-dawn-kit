# Security policy

Please report vulnerabilities privately through GitHub:
**Security → Report a vulnerability** on this repository.
Don't open a public issue for security problems.

Fixes are released as a new patch version. Published tags are never moved.

## Development security checklist

For anyone, person or agent, who changes or reviews code here or adds a dependency. **Today** describes the code and settings now, **Rule** is what a change must keep, **Suggested** is advice that nothing enforces. A change that alters an item updates it in the same pull request.

### What is trusted

- Untrusted: document text (Markdown, raw HTML, Mermaid, math), data files (JSON, YAML, JSON Lines), HTML documents, paths and URLs written inside documents, theme files, and new code arriving with a dependency update.
- Trusted: the files and folders the user or the host app chooses explicitly.

### Script injection (XSS) and network access

- **Today:** the Markdown preview page's CSP starts at `default-src 'none'`. Scripts load only from the kit's `marsdawn-app:` scheme, with no inline script and no `eval`; inline styles are allowed. The data document page (`data.html`) is stricter.
- **Today:** raw HTML reaches the preview. `RawHTMLSafety` renames `link`, `iframe`, `object`, `embed` and similar tags, and `preview.js` removes such elements again, plus `script`, `meta` and `base`.
- **Rule:** keep both layers. A CSP doesn't stop `preconnect`, and the content rule lists are not verified to stop `dns-prefetch`.
- **Today:** Mermaid runs with `securityLevel: "strict"`; KaTeX with `trust: false`, `maxExpand: 1000` and `maxSize: 50`. **Rule:** don't relax these or the CSP.
- **Today:** content rule lists block web requests. Remote images are off by default, and https only when on. `PreviewWKWebView` (macOS) refuses to load until a list is applied.
- **Rule:** a host attaches the matching list (`PreviewContentRules` or `HTMLContentRules`) before loading any page.
- **Today:** an HTML document starts as `HTMLContentPolicy.blocked`: no scripts, no network. `.running` allows inline and https scripts in a sandboxed page, without `eval` or plain http.
- **Rule:** switch to `.running` only on an explicit action by the reader, for that document.
- **Rule:** document text goes into JavaScript JSON-encoded or as `callAsyncJavaScript` arguments, never by string concatenation. Serve local files through the kit's scheme handlers and `ScopedFileReader` (no symlinks below the granted folder), not `file://`.

### Denial of service

- **Today:** by default `ParseLimits` refuses Markdown over 16 MiB or 500,000 nodes, and caps nesting depth at 256. A caller can change the byte and node limits.
- **Today:** data documents, HTML documents, document images and theme files have their own size and count caps (`DataDocumentPreview`, `HTMLDocumentSchemeHandler`, `DocumentAssetSchemeHandler`, `ThemeValidator`). Export stops waiting for page content after 20 seconds.
- **Rule:** a new parser or reader of untrusted input gets a size, depth or time cap that applies before the expensive step, with a test at the limit.
- **Today:** the kit adds no sandbox of its own beyond WebKit's. Its Swift code and the `marsdawn` CLI run with the caller's permissions.
- **Suggested:** these caps don't promise bounded memory or time for a service. If you render strangers' documents on a server, isolate that process yourself.

### Dependencies and supply chain

- **Today:** `swift-markdown`, `swift-cmark` and `swift-argument-parser` are declared with `from:`. The committed `Package.resolved` pins this repository's builds; a package that depends on the kit resolves its own versions.
- **Today:** Mermaid, highlight.js, KaTeX and js-yaml are vendored; their four `.min.js` bundles ship LZFSE-compressed (`*.lzfse`, decompressed on read by `CompressedResourceStore`). Versions are listed in `NOTICE`, uncompressed SHA-256 digests in `vendor/LICENSE-*.txt`, and the `Vendored*Tests` and `CompressedResourceTests` suites fail on a mismatch.
- **Today:** GitHub Actions are pinned to commit SHAs, workflows start with `permissions: {}`, and CI checks the SwiftLint download's SHA-256. Dependabot is configured for weekly version-update pull requests for Actions and Swift packages. Those are not a vulnerability scan and don't cover the vendored files.
- **Rule:** a new dependency needs a stated reason and comes from its official upstream: no `branch:` pins, no pasted code of unknown origin. To update a vendored JS file, put the new uncompressed file in `Sources/MarsDawnKit/Resources/Preview/vendor/`, update its `LICENSE-*.txt` record (version, source, uncompressed SHA-256) and `NOTICE`, run `swift Scripts/compress-preview-vendor.swift`, and run the tests (`Vendored*Tests` and `CompressedResourceTests`).
- **Rule:** say in the pull request when a change adds a build plugin, macro, build script or binary. Don't run pull request code from `pull_request_target` or `workflow_run`.
- **Suggested:** before a release, look up advisories for each vendored library and Swift package, for example `gh api -X GET advisories -f ecosystem=npm -f affects=mermaid@<version>` or `-f ecosystem=swift -f affects=github.com/swiftlang/swift-markdown`.

### Out of scope

- Cloud and multi-tenant threats (server-side DDoS, tenant isolation, accounts, backend API access control). This repository is a library and a command-line tool that run on the user's own machine, with no server component. CI and the supply chain above are in scope.
- Extra confirmation for files and folders the user explicitly chose.
- A document the reader chose to run that loads https scripts or sends data: that is what running it means. Running without that choice, getting out of the sandbox, or reading the contents of other local files is a vulnerability; report it as described above.
