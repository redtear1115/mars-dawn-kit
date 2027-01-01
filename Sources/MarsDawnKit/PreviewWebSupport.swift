import Foundation
import os
import WebKit

/// Serves the bundled preview page (HTML, CSS, mermaid.js, highlight.js, KaTeX and its
/// fonts) from a private URL scheme so the page can run under a strict
/// Content-Security-Policy.
public final class PreviewSchemeHandler: NSObject, WKURLSchemeHandler {
    public nonisolated static let scheme = "marsdawn-app"
    public nonisolated static let pageURL: URL = {
        guard let url = URL(string: "\(scheme)://preview/index.html") else {
            preconditionFailure("The preview page URL is built from constants and must parse")
        }
        return url
    }()
    /// Generated from the registry's themes rather than read from the bundle.
    nonisolated static let themesStylesheetName = "themes.css"

    /// The query item naming the registry snapshot a page's stylesheets come from (kit #126, L4):
    /// `index.html` is served with its `themes.css` and `preview.css` links carrying the token of
    /// the snapshot that was current then, so both stylesheets of one page load come from the
    /// same snapshot even if the registry changes between the two requests.
    ///
    /// A page served while the registry holds just the built-ins (a host that never loads a
    /// directory) is served exactly as before, with plain links, and a stylesheet request that
    /// names no snapshot is answered from the built-ins alone -- so such a page's two
    /// stylesheets also come from one snapshot, whatever the registry does in between.
    nonisolated static let snapshotQueryItem = "snapshot"
    /// How many recent page loads' snapshots a handler keeps for their stylesheet requests.
    nonisolated static let pinnedSnapshotLimit = 8

    /// Where `preview.css`'s per-theme rules (kit #124) are spliced in, at the exact position the
    /// hand-written rules occupied (see the marker's comment in `preview.css` for why the
    /// position matters).
    nonisolated static let themeRulesMarker = "/* MARSDAWN-GENERATED-THEME-RULES */"

    /// Content types for the file kinds the Preview folder holds, by lower-case extension.
    ///
    /// A fixed table, not `UTType(filenameExtension:)`: that has no answer for `woff2`
    /// (`preferredMIMEType` is nil), so KaTeX's fonts would be served as
    /// `application/octet-stream` and, with `nosniff` below, never load. The html, css and
    /// js spellings are the ones `UTType` gave before, so nothing else changes.
    ///
    /// An extension not listed here is served as `application/octet-stream`, which
    /// `nosniff` then stops the page from using as script, style or font. Add a kind here
    /// deliberately rather than widening the fallback.
    nonisolated static let contentTypes: [String: String] = [
        "html": "text/html",
        "css": "text/css",
        "js": "text/javascript",
        "woff2": "font/woff2",
    ]

    nonisolated static func contentType(forPathExtension pathExtension: String) -> String {
        contentTypes[pathExtension.lowercased()] ?? "application/octet-stream"
    }

    /// Placeholder in index.html's CSP `img-src`, filled per load.
    nonisolated static let remoteImagesToken = "__REMOTE_IMAGE_SOURCES__"
    nonisolated static let remoteImagesQueryItem = "remote-images"

    /// Rollback switch (mars-dawn#805): absent or true loads KaTeX and highlight.js on demand;
    /// false restores the eager tags in `index.html`.
    public nonisolated static let loadsLibrariesOnDemandKey = "loadsPreviewLibrariesOnDemand"

    nonisolated static func loadsLibrariesOnDemand(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: loadsLibrariesOnDemandKey) == nil ? true : defaults.bool(forKey: loadsLibrariesOnDemandKey)
    }

    /// Inserts the eager KaTeX and highlight.js tags back into `index.html` when on-demand loading
    /// is disabled: KaTeX's stylesheet before `preview.css` so `preview.css` keeps overriding it,
    /// and both scripts before `preview.js`.
    nonisolated static func insertingEagerLibraries(_ html: Data) -> Data {
        let previewCSS = #"<link rel="stylesheet" href="preview.css">"#
        let previewJS = #"<script src="preview.js"></script>"#
        let text = String(decoding: html, as: UTF8.self)
            .replacingOccurrences(
                of: previewCSS,
                with: #"<link rel="stylesheet" href="vendor/katex.min.css">"# + "\n" + previewCSS
            )
            .replacingOccurrences(
                of: previewJS,
                with: #"<script src="vendor/highlight.min.js"></script>"# + "\n"
                    + #"<script src="vendor/katex.min.js"></script>"# + "\n" + previewJS
            )
        return Data(text.utf8)
    }

    /// The page URL with the initial theme applied before first paint. Remote (https) images
    /// are blocked by the page's CSP unless `allowRemoteImages` is set.
    public nonisolated static func pageURL(theme: PreviewTheme, allowRemoteImages: Bool = false) -> URL {
        var components = pageURLComponents()
        components.queryItems = [URLQueryItem(name: "theme", value: theme.id)]
        if allowRemoteImages {
            components.queryItems?.append(URLQueryItem(name: remoteImagesQueryItem, value: "1"))
        }
        return pageURL(from: components)
    }

    /// The page URL with separate light and dark themes applied before first paint (S2).
    /// `theme-boot.js` picks between them by `prefers-color-scheme`. Remote (https) images
    /// are blocked by the page's CSP unless `allowRemoteImages` is set.
    public nonisolated static func pageURL(lightTheme: PreviewTheme, darkTheme: PreviewTheme, allowRemoteImages: Bool = false) -> URL {
        var components = pageURLComponents()
        components.queryItems = [
            URLQueryItem(name: "theme", value: lightTheme.id),
            URLQueryItem(name: "darkTheme", value: darkTheme.id),
        ]
        if allowRemoteImages {
            components.queryItems?.append(URLQueryItem(name: remoteImagesQueryItem, value: "1"))
        }
        return pageURL(from: components)
    }

    private nonisolated static func pageURLComponents() -> URLComponents {
        guard let components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false) else {
            preconditionFailure("The preview page URL must split into components")
        }
        return components
    }

    private nonisolated static func pageURL(from components: URLComponents) -> URL {
        guard let url = components.url else {
            preconditionFailure("The preview page URL with only query items added must still form a URL")
        }
        return url
    }

    /// index.html with its CSP completed for the requested remote-image policy.
    nonisolated static func page(_ html: Data, for requestURL: URL) -> Data {
        let items = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let allowRemote = items.contains { $0.name == remoteImagesQueryItem && $0.value == "1" }
        let text = String(decoding: html, as: UTF8.self)
            .replacingOccurrences(of: remoteImagesToken, with: allowRemote ? "https:" : "")
        return Data(text.utf8)
    }

    /// `preview.css` with the current registry's generated per-theme rules spliced in at the
    /// marker (kit #124), keeping the cascade position the hand-written rules had.
    nonisolated static func splicedPreviewCSS(_ css: Data) -> Data {
        splicedPreviewCSS(css, snapshot: ThemeRegistry.current.snapshot)
    }

    /// `preview.css` with `snapshot`'s per-theme rules spliced in at the marker.
    nonisolated static func splicedPreviewCSS(_ css: Data, snapshot: ThemeRegistry.Snapshot) -> Data {
        let text = String(decoding: css, as: UTF8.self)
        guard text.contains(themeRulesMarker) else { return css }
        return Data(text.replacingOccurrences(of: themeRulesMarker, with: snapshot.rulesCSS).utf8)
    }

    /// The stylesheet links `index.html` carries, each rewritten to name `token`'s snapshot.
    nonisolated static let pinnedStylesheets = [themesStylesheetName, "preview.css"]
    /// The one generated stylesheet the JSON and YAML page (`data.html`, kit #128) links; its own
    /// `data.css` takes no generated rules, so it needs no snapshot.
    nonisolated static let dataPagePinnedStylesheets = [themesStylesheetName]

    /// `index.html` (or the page `page` names) with its stylesheet links in `names` naming the
    /// snapshot `token`. If the page doesn't have exactly one of each link (a changed template),
    /// it is served unchanged, and its stylesheets, naming no snapshot, get the built-ins alone.
    nonisolated static func pinningStylesheets(_ html: Data, token: UInt64, names: [String] = pinnedStylesheets, page: String = "index.html") -> Data {
        var text = String(decoding: html, as: UTF8.self)
        for name in names {
            let link = "href=\"\(name)\""
            guard text.components(separatedBy: link).count == 2 else {
                log.fault("PREVIEW-SNAPSHOT-UNPINNED: \(page, privacy: .public) doesn't link \(name, privacy: .public) exactly once")
                return html
            }
            text = text.replacingOccurrences(of: link, with: "href=\"\(name)?\(snapshotQueryItem)=\(token)\"")
        }
        return Data(text.utf8)
    }

    private nonisolated static let log = Logger(subsystem: "dev.southern-light.marsdawn-kit", category: "PreviewScheme")

    nonisolated static var bundledRootURL: URL? {
        Bundle.module.url(forResource: "Preview", withExtension: nil)
    }

    /// The bundled Preview folder, or nil if the bundle doesn't have it.
    private let rootURL: URL?

    /// Where the served themes come from: the process registry, unless a test put another in place.
    private let registry: ThemeRegistry

    /// In-process cache for bundled static files.
    private let cache: PreviewResourceCache

    /// Whether KaTeX and highlight.js load on demand (`true`) or eagerly via `index.html` (`false`).
    private let loadsLibrariesOnDemand: Bool

    /// The snapshots recent `index.html` loads were served from, by token, oldest first.
    private let pinned = OSAllocatedUnfairLock(initialState: [ThemeRegistry.Snapshot]())

    override public convenience init() {
        self.init(rootURL: Self.bundledRootURL)
    }

    /// With no Preview folder (a damaged install, or a bundle lookup an OS update changed), the
    /// handler serves nothing and every page load fails, so the app shows its preview failure
    /// and keeps working instead of trapping when the first preview is built (#6 in the app).
    init(
        rootURL: URL?,
        registry: ThemeRegistry = .current,
        cache: PreviewResourceCache = .shared,
        loadsLibrariesOnDemand: Bool? = nil
    ) {
        self.rootURL = rootURL?.standardizedFileURL
        self.registry = registry
        self.cache = cache
        self.loadsLibrariesOnDemand = loadsLibrariesOnDemand ?? Self.loadsLibrariesOnDemand()
        super.init()
        if rootURL == nil {
            Self.log.fault("PREVIEW-RESOURCE-MISSING: the bundled Preview folder wasn't found; previews won't load")
        }
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let requestURL = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let data: Data
        let pathExtension: String
        if requestURL.path == "/\(Self.themesStylesheetName)" {
            data = Data(snapshot(for: requestURL).variablesCSS.utf8)
            pathExtension = "css"
        } else if let fileURL = resolve(requestURL), let contents = cache.data(for: fileURL) {
            if fileURL.lastPathComponent == "index.html" {
                let withPolicy = Self.page(contents, for: requestURL)
                let page = loadsLibrariesOnDemand ? withPolicy : Self.insertingEagerLibraries(withPolicy)
                let snapshot = registry.snapshot
                if snapshot === ThemeRegistry.builtIns {
                    data = page
                } else {
                    data = Self.pinningStylesheets(page, token: pin(snapshot).token)
                }
            } else if fileURL.lastPathComponent == DataDocumentPreview.pageName {
                // The JSON and YAML page: its themes.css pinned like index.html's, and nothing
                // else filled in (it has no remote-image token and no generated rules).
                let snapshot = registry.snapshot
                if snapshot === ThemeRegistry.builtIns {
                    data = contents
                } else {
                    data = Self.pinningStylesheets(contents, token: pin(snapshot).token,
                                                   names: Self.dataPagePinnedStylesheets, page: DataDocumentPreview.pageName)
                }
            } else if fileURL.lastPathComponent == "preview.css" {
                data = Self.splicedPreviewCSS(contents, snapshot: snapshot(for: requestURL))
            } else {
                data = contents
            }
            pathExtension = fileURL.pathExtension
        } else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        guard let response = HTTPURLResponse(
            url: requestURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": Self.contentType(forPathExtension: pathExtension),
                "Content-Length": "\(data.count)",
                // The types above are the page's whole contract; never let WebKit guess
                // another one from the bytes.
                "X-Content-Type-Options": "nosniff",
            ]
        ) else {
            preconditionFailure("A 200 response for the page's own request URL must be constructible")
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    /// Keeps `snapshot` for the stylesheet requests of the page being served.
    private func pin(_ snapshot: ThemeRegistry.Snapshot) -> ThemeRegistry.Snapshot {
        pinned.withLock { list in
            list.removeAll { $0.token == snapshot.token }
            list.append(snapshot)
            if list.count > Self.pinnedSnapshotLimit { list.removeFirst(list.count - Self.pinnedSnapshotLimit) }
        }
        return snapshot
    }

    /// The snapshot a stylesheet request names. A request naming no snapshot comes from a page
    /// served from the built-ins alone, so it gets the built-ins; one naming a snapshot this
    /// handler no longer holds (more than `pinnedSnapshotLimit` page loads since) gets the
    /// registry's current one.
    private func snapshot(for requestURL: URL) -> ThemeRegistry.Snapshot {
        let items = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let value = items.first(where: { $0.name == Self.snapshotQueryItem })?.value else {
            return ThemeRegistry.builtIns
        }
        if let token = UInt64(value), let snapshot = pinned.withLock({ list in list.first { $0.token == token } }) {
            return snapshot
        }
        Self.log.error("PREVIEW-SNAPSHOT-EXPIRED: a stylesheet named a snapshot no longer held; serving the current one")
        return registry.snapshot
    }

    /// Maps a request path to a file inside the bundled Preview folder, rejecting traversal.
    private func resolve(_ url: URL) -> URL? {
        guard let rootURL else { return nil }
        let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !relative.isEmpty else { return nil }
        let candidate = rootURL.appendingPathComponent(relative).standardizedFileURL
        guard candidate.path.hasPrefix(rootURL.path + "/") else { return nil }
        return candidate
    }
}

@MainActor
public enum PreviewWebView {
    /// Name of the script message handler the page uses to forward console errors.
    public nonisolated static let logHandlerName = "log"
    /// Message handler receiving `{line, atEnd}` when the user scrolls the preview.
    public nonisolated static let scrollHandlerName = "scrollSync"

    /// Message handler the page calls when the user asks to grant folder access for images.
    public nonisolated static let assetAccessHandlerName = "assetAccess"

    public static func makeConfiguration(assets: DocumentAssetSchemeHandler? = nil) -> WKWebViewConfiguration {
        makeConfiguration(assets: assets, loadsLibrariesOnDemand: nil)
    }

    /// `loadsLibrariesOnDemand: false` has KaTeX and highlight.js in the page from the start,
    /// whatever the rollback switch says (`nil` follows the switch). PDF export passes `false`: it
    /// has no first paint to speed up, and on macOS 26 a late load changed the text order between
    /// two exports of the same document (mars-dawn#805).
    package static func makeConfiguration(
        assets: DocumentAssetSchemeHandler?,
        loadsLibrariesOnDemand: Bool?
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        let pages = PreviewSchemeHandler(
            rootURL: PreviewSchemeHandler.bundledRootURL, loadsLibrariesOnDemand: loadsLibrariesOnDemand
        )
        configuration.setURLSchemeHandler(pages, forURLScheme: PreviewSchemeHandler.scheme)
        if let assets {
            configuration.setURLSchemeHandler(assets, forURLScheme: DocumentAssetSchemeHandler.scheme)
        }
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        return configuration
    }

    /// JavaScript that replaces the preview content with a freshly rendered fragment.
    /// `lineCount` lets scroll sync map the document's end. `calloutTitles` are the default titles
    /// of callouts (#135); `nil` takes the process's preferred languages (`CalloutTitles.preferred()`).
    public nonisolated static func updateScript(html: String, lineCount: Int = 0, calloutTitles: CalloutTitles? = nil) -> String {
        setLabelsPrefix(calloutTitles: calloutTitles)
            + "window.MarsDawn && MarsDawn.update(\(jsonStringLiteral(html)), \(lineCount));"
    }

    /// Script evaluating to `true` when the page took the update, `false` when it could not (call again with previous: nil).
    public nonisolated static func blockUpdateScript(model: BlockModel, previous: BlockModel?, calloutTitles: CalloutTitles? = nil) -> String {
        let prefix = setLabelsPrefix(calloutTitles: calloutTitles)
        if model.fullUpdateReason != nil {
            return prefix + "(window.MarsDawn ? (MarsDawn.update(\(jsonStringLiteral(model.html)), \(model.lineCount)), true) : false);"
        }
        let patch = model.patch(from: previous)
        let ops: [Any] = patch.operations.map { op in
            switch op {
            case .keep(let from, let count, let lineDelta):
                return [from, count, lineDelta]
            case .insert(let block):
                return [
                    "id": block.id,
                    "line": block.startLine.map { $0 as Any } ?? NSNull(),
                    "html": block.template,
                ] as [String: Any]
            }
        }
        let payload: [String: Any] = [
            "base": patch.baseRevision.map { $0 as Any } ?? NSNull(),
            "revision": patch.revision,
            "language": patch.language.map { $0 as Any } ?? NSNull(),
            "lines": patch.lineCount,
            "ops": ops,
        ]
        return prefix + "Boolean(window.MarsDawn && MarsDawn.updateBlocks && MarsDawn.updateBlocks(\(encodedJSON(payload, options: [.sortedKeys]))));"
    }

    /// The labels' wording travels with every update, so each host (app, Quick Look, export)
    /// shows the kit's own localization without a separate call.
    private nonisolated static func setLabelsPrefix(calloutTitles: CalloutTitles?) -> String {
        let titles = (calloutTitles ?? .preferred()).labelsObject
        return "window.MarsDawn && MarsDawn.setLabels({ diagramLimitNote: \(jsonStringLiteral(diagramLimitNoteLabel)), "
            + "calloutTitles: \(titles), fold: \(foldLabelsObject) }); "
    }

    /// Note shown under a Mermaid diagram that was left as source because the document has too
    /// many diagrams (mars-dawn-kit#95). The kit owns this wording, as with the http image label.
    public nonisolated static var diagramLimitNoteLabel: String {
        String(localized: "Not rendered: too many diagrams in this document. Source shown.", bundle: .module)
    }

    /// One run of source lines that differs from the app's baseline (mars-dawn#358). `firstLine` is
    /// 1-based, in the text on screen; a deletion at the end of a document uses the last line.
    public struct ChangeMark: Equatable, Sendable {
        public enum Kind: String, Sendable { case added, changed, removed }

        public let firstLine: Int
        public let lineCount: Int
        public let kind: Kind

        public init(firstLine: Int, lineCount: Int, kind: Kind) {
            self.firstLine = firstLine
            self.lineCount = lineCount
            self.kind = kind
        }
    }

    /// JavaScript that replaces the page's change marks. An empty list clears them. Marks must be
    /// for the text on screen: the page keeps them through `update()`, and compares nothing.
    /// `currentLine` is the `firstLine` of the mark the reader is on, if any.
    public nonisolated static func changeMarksScript(_ marks: [ChangeMark], currentLine: Int? = nil) -> String {
        let payload: [String: Any] = [
            "marks": marks.map {
                ["firstLine": $0.firstLine, "lineCount": $0.lineCount, "kind": $0.kind.rawValue] as [String: Any]
            },
            "currentLine": currentLine.map { $0 as Any } ?? NSNull(),
        ]
        return "window.MarsDawn?.setChangeMarks?.(\(encodedJSON(payload, options: [.sortedKeys])));"
    }

    // MARK: Viewer folding (mars-dawn#300)
    //
    // The reader folds the page, never the file: the page posts nothing about it, keeps no
    // state beyond the session, and prints and exports everything. The kit owns the labels, as
    // with `diagramLimitNoteLabel`; they travel with every update in `updateScript`.
    // PROPOSED COPY, pending approval (mars-dawn#300): only English and zh-Hant have them;
    // the other languages fall back to English until the copy is approved.

    /// Folds the page to its headings down to `level` (1...6, clamped): View ▸ Collapse All to H2
    /// passes 2, leaving the h1 and h2 headings and whatever comes before the first heading.
    public nonisolated static func collapseAllScript(level: Int) -> String {
        "window.MarsDawn && MarsDawn.collapseAll && MarsDawn.collapseAll(\(min(6, max(1, level))));"
    }

    /// Unfolds every heading, code block, image and diagram the reader folded.
    public nonisolated static func expandAllScript() -> String {
        "window.MarsDawn && MarsDawn.expandAll && MarsDawn.expandAll();"
    }

    /// A folded code block's row, e.g. "Code, 40 lines": a format with one `%d`, which the page
    /// fills in. Only blocks of more than 20 lines can fold, so it is never singular.
    public nonisolated static var foldCodeLabelFormat: String { kitString("Code, %d lines") }
    /// A folded image's row.
    public nonisolated static var foldImageLabel: String { kitString("Image") }
    /// A folded Mermaid diagram's row.
    public nonisolated static var foldDiagramLabel: String { kitString("Diagram") }
    /// Accessible name of a heading's arrow while its section is shown.
    public nonisolated static var collapseSectionLabel: String { kitString("Collapse section") }
    /// Accessible name of a heading's arrow while its section is folded.
    public nonisolated static var expandSectionLabel: String { kitString("Expand section") }
    /// Accessible name of a code block's, image's or diagram's control while it is shown.
    public nonisolated static var collapseBlockLabel: String { kitString("Collapse") }

    /// The `fold` member of `setLabels`'s object.
    nonisolated static var foldLabelsObject: String {
        let labels: [(String, String)] = [
            ("code", foldCodeLabelFormat), ("image", foldImageLabel), ("diagram", foldDiagramLabel),
            ("collapseSection", collapseSectionLabel), ("expandSection", expandSectionLabel),
            ("collapse", collapseBlockLabel),
        ]
        return "{ " + labels.map { "\($0.0): \(jsonStringLiteral($0.1))" }.joined(separator: ", ") + " }"
    }

    /// `key` from the kit's own table in the process's preferred language. Plain lookup, so a
    /// `%d` in the key is part of the key (no format arguments are applied here).
    private nonisolated static func kitString(_ key: String) -> String {
        Bundle.module.localizedString(forKey: key, value: nil, table: nil)
    }

    /// JavaScript that scrolls the preview to a (fractional, 1-based) source line.
    public nonisolated static func scrollScript(line: Double, atEnd: Bool) -> String {
        let safeLine = line.isFinite ? max(1, line) : 1
        return "window.MarsDawn && MarsDawn.scrollToLine(\(safeLine), \(atEnd));"
    }

    /// JavaScript for iOS Dynamic Type. Mac, Quick Look and export never call it.
    public nonisolated static func textScaleScript(_ scale: Double) -> String {
        let safeScale = scale.isFinite && scale > 0 ? min(scale, 2) : 1
        return "window.MarsDawn && MarsDawn.setTextScale(\(safeScale));"
    }

    /// Enables visible-first Mermaid diagram rendering so diagrams in the viewport draw before
    /// offscreen ones. The interactive host runs this after the page loads; export and Quick Look
    /// must not.
    public nonisolated static let visibleFirstDiagramsScript =
        "window.MarsDawn && MarsDawn.setVisibleFirst && MarsDawn.setVisibleFirst(true);"

    /// JavaScript that switches the page to another theme, re-rendering diagrams.
    public nonisolated static func themeScript(_ theme: PreviewTheme) -> String {
        "window.MarsDawn && MarsDawn.setTheme(\(jsonStringLiteral(theme.id)));"
    }

    /// JavaScript that switches the page to separate light and dark themes (S2), re-rendering
    /// diagrams. The page keeps whichever one matches the current color scheme.
    public nonisolated static func themeScript(light: PreviewTheme, dark: PreviewTheme) -> String {
        "window.MarsDawn && MarsDawn.setThemes(\(jsonStringLiteral(light.id)), \(jsonStringLiteral(dark.id)));"
    }

    /// Message handler the page calls when the user asks to load remote images.
    public nonisolated static let loadRemoteImagesHandlerName = "loadRemoteImages"

    /// Message handler the page calls when the user asks to download remote images.
    public nonisolated static let downloadRemoteImagesHandlerName = "downloadRemoteImages"

    /// Label for a blocked remote image's placeholder, e.g. "Web image: example.com". Exported
    /// and printed pages have no window to ask for this, so they use the kit's own localization
    /// rather than a caller-supplied string (matches the app's own "Web image" wording).
    public nonisolated static var webImagePlaceholderLabel: String {
        String(localized: "Web image", bundle: .module)
    }

    /// Label for a local image the page couldn't load, used when the reason (missing file vs.
    /// no folder access) isn't known, as when exporting or printing.
    public nonisolated static var unloadableImagePlaceholderLabel: String {
        String(localized: "Image not available", bundle: .module)
    }

    /// Label for an `http` image's placeholder. Unlike a blocked `https` image, this one is not
    /// waiting on a setting: the page's CSP only ever admits `https`, so the label says why rather
    /// than offering to load it. The kit owns this wording, rather than taking it from the caller
    /// like the remote-image labels, because it states the page's own policy.
    public nonisolated static var insecureImagePlaceholderLabel: String {
        String(localized: "Not loaded: unencrypted connection (http)", bundle: .module)
    }

    /// `key`'s translation in `.module`'s own strings table for `localization` (e.g. "zh-Hant"),
    /// bypassing the current process locale. `String(localized:bundle:locale:)`'s `locale:`
    /// override isn't honored for a Swift package's resource bundle, so tests that need to check
    /// a specific translation (rather than whatever locale the test process happens to run under)
    /// go through the bundle's own `.lproj` folder directly instead. The folder's name is matched
    /// without regard to case: SwiftPM in Xcode 26 writes `zh-hant.lproj`, Xcode 27 `zh-Hant.lproj`.
    static func moduleLocalizedString(_ key: String, localization: String) -> String? {
        guard let name = Bundle.module.localizations.first(where: { $0.caseInsensitiveCompare(localization) == .orderedSame }),
              let path = Bundle.module.path(forResource: name, ofType: "lproj"),
              let bundle = Bundle(path: path)
        else { return nil }
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    /// Tells the page whether remote images are blocked, so it can offer to load them.
    ///
    /// `insecureLabel` is for `http` images, which no setting loads; it defaults to the kit's own
    /// localized wording, so a caller that has no opinion gets the right text.
    /// A non-empty `downloadButtonLabel` adds an optional download action beside the load button.
    public nonisolated static func remoteImagesScript(
        blocked: Bool,
        message: String,
        buttonLabel: String,
        placeholderLabel: String,
        insecureLabel: String? = nil,
        downloadButtonLabel: String? = nil
    ) -> String {
        var state: [String: Any] = [
            "blocked": blocked,
            "message": message,
            "buttonLabel": buttonLabel,
            "placeholderLabel": placeholderLabel,
            "insecureLabel": insecureLabel ?? insecureImagePlaceholderLabel,
        ]
        if let downloadButtonLabel, !downloadButtonLabel.isEmpty {
            state["downloadButtonLabel"] = downloadButtonLabel
        }
        return "window.MarsDawn && MarsDawn.setRemoteImageState(\(encodedJSON(state, options: [.sortedKeys])));"
    }

    /// Tells the page whether local images are blocked by missing folder access, with UI labels,
    /// and retries images that failed to load.
    public nonisolated static func assetStateScript(needsAccess: Bool, grantLabel: String, missingLabel: String, blockedLabel: String) -> String {
        let state: [String: Any] = [
            "needsAccess": needsAccess,
            "grantLabel": grantLabel,
            "missingLabel": missingLabel,
            "blockedLabel": blockedLabel,
        ]
        return "window.MarsDawn && MarsDawn.setAssetState(\(encodedJSON(state, options: [.sortedKeys])));"
    }

    nonisolated static func jsonStringLiteral(_ string: String) -> String {
        encodedJSON(string, options: [.fragmentsAllowed])
    }
}

/// JSON text of `object`, which must be a value the kit built from JSON types only.
func encodedJSON(_ object: Any, options: JSONSerialization.WritingOptions) -> String {
    do {
        let data = try JSONSerialization.data(withJSONObject: object, options: options)
        return String(decoding: data, as: UTF8.self)
    } catch {
        preconditionFailure("The kit's own JSON values must serialize: \(error)")
    }
}

/// Content rule lists that keep the preview web views off the network.
///
/// The page's CSP is the first layer; these lists are the second, and also cover requests the
/// CSP doesn't govern, such as `<link rel=preconnect>` (`PreconnectRuleBehaviorTests` watches a
/// real preconnect being stopped). Attach the list for the page's remote-image state before
/// loading the page.
///
/// `<link rel=dns-prefetch>` is not known to be covered. WebKit hands it to `prefetchDNSIfNeeded`,
/// which is not a resource load and so plausibly never reaches the content-rule check. Watching
/// mDNSResponder's log on one Mac saw no lookup with or without the rules, but that same watch
/// saw none for an ordinary `<img>` load either, so it shows nothing. Treat dns-prefetch as
/// unverified here: the guards that hold are `RawHTMLSafety`'s rename and preview.js's element
/// filter, which keep a real `link` element out of the page.
@MainActor
public enum PreviewContentRules {
    /// Bump when the rules change, so a list compiled from older rules is never reused.
    nonisolated static let version = 2
    nonisolated static let identifierPrefix = "dev.southern-light.marsdawn.preview-rules"
    /// Every web and WebSocket URL, whatever the case of the scheme. WebKit's rule regexes
    /// have no alternation (`|`), so the schemes take one filter each.
    nonisolated static let networkURLFilters = ["^https?:", "^wss?:"]
    /// The encrypted ones. Only these are ever lifted: MarsDawn supports https only, so
    /// plaintext http stays blocked in every state, and is never upgraded either.
    nonisolated static let secureURLFilters = ["^https:", "^wss:"]

    /// The store identifier of the list for a remote-image state.
    public nonisolated static func identifier(allowRemoteImages: Bool) -> String {
        "\(identifierPrefix).v\(version).\(allowRemoteImages ? "remote-images-allowed" : "blocked")"
    }

    /// Rule list JSON. Blocked: every web request. Allowed: every web request except https images.
    public nonisolated static func encodedRules(allowRemoteImages: Bool) -> String {
        var rules: [[String: Any]] = networkURLFilters.map { filter in
            ["trigger": ["url-filter": filter], "action": ["type": "block"]]
        }
        if allowRemoteImages {
            // Rules apply in order: lift the block for https images only, so every other type,
            // and plaintext http whatever the type, stays blocked.
            rules += secureURLFilters.map { filter in
                ["trigger": ["url-filter": filter, "resource-type": ["image"]], "action": ["type": "ignore-previous-rules"]]
            }
        }
        return encodedJSON(rules, options: [.sortedKeys])
    }

    private static var compiled: [Bool: Task<WKContentRuleList, any Error>] = [:]

    public enum CompileError: Error {
        case noList
    }

    /// The compiled list for a remote-image state, compiled once per process.
    /// A failed compile isn't cached, so a later call tries again.
    public static func ruleList(allowRemoteImages: Bool) async throws -> WKContentRuleList {
        if let task = compiled[allowRemoteImages] {
            return try await task.value
        }
        let identifier = identifier(allowRemoteImages: allowRemoteImages)
        let rules = encodedRules(allowRemoteImages: allowRemoteImages)
        let task = Task { @MainActor () throws -> WKContentRuleList in
            try await ContentRuleCompile.list(identifier: identifier, rules: rules)
        }
        compiled[allowRemoteImages] = task
        do {
            return try await task.value
        } catch {
            if compiled[allowRemoteImages] == task { compiled[allowRemoteImages] = nil }
            throw error
        }
    }
}
