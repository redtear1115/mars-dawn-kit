#if os(macOS)
import AppKit
import Foundation
import MarsDawnKit
import WebKit

/// Error reported by the export page's readiness watcher script.
struct ExportPageScriptError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

/// Receives readiness notifications posted by `DocumentExporter.notifyWhenReadyScript(token:)`.
///
/// Holds no reference to `ExportPage` or its `WKWebView`, so registering it on the web view's
/// `WKUserContentController` does not create a retain cycle.
@MainActor
final class ReadinessRelay: NSObject, WKScriptMessageHandler {
    nonisolated static let name = "exportReady"

    private var waiter: (token: String, continuation: AsyncThrowingStream<Void, Error>.Continuation)?

    func setWaiter(token: String, continuation: AsyncThrowingStream<Void, Error>.Continuation) {
        waiter?.continuation.finish()
        waiter = (token, continuation)
    }

    func clear(token: String? = nil) {
        take(token)?.finish()
    }

    func fail(_ error: Error, token: String? = nil) {
        take(token)?.finish(throwing: error)
    }

    /// Removes and returns the waiter, if there is one and it is `token`'s (any, for nil).
    private func take(_ token: String?) -> AsyncThrowingStream<Void, Error>.Continuation? {
        guard let waiter, token == nil || waiter.token == token else { return nil }
        self.waiter = nil
        return waiter.continuation
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let token = body["token"] as? String,
              let continuation = take(token)
        else { return }
        if let error = body["error"] as? String {
            continuation.finish(throwing: ExportPageScriptError(message: error))
        } else {
            continuation.yield()
            continuation.finish()
        }
    }
}

/// The offscreen WebKit page behind `DocumentExporter`.
///
/// Building a `WKWebView` and booting its WebContent process is the expensive part of an export.
/// `ExportPage` keeps the web view, asset scheme handler and readiness bridge together so a
/// completed file export can pre-warm a brand-new spare page for the next export.
@MainActor
final class ExportPage: NSObject, WKNavigationDelegate {
    private struct WarmUpTimeout: Error {}

    let webView: PreviewWKWebView
    let assets: DocumentAssetSchemeHandler
    let readiness: ReadinessRelay
    let allowRemoteImages: Bool

    /// Waiting for `warmUp`'s navigation; nil otherwise, and then nothing may navigate.
    private var warmUpLoad: AsyncThrowingStream<Void, Error>.Continuation?

    init(allowRemoteImages: Bool) {
        let assets = DocumentAssetSchemeHandler()
        let readiness = ReadinessRelay()
        // KaTeX and highlight.js load with the page here, so the printed text doesn't depend on
        // when they arrive (mars-dawn#805).
        let configuration = PreviewWebView.makeConfiguration(assets: assets, loadsLibrariesOnDemand: false)
        configuration.preferences.shouldPrintBackgrounds = true
        // Registered here only, never in `PreviewWebView.makeConfiguration`, so the app's live
        // preview gets no new script-message bridge.
        configuration.userContentController.add(readiness, name: ReadinessRelay.name)
        let webView = PreviewWKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 1000), configuration: configuration)
        webView.appearance = NSAppearance(named: .aqua)
        self.webView = webView
        self.assets = assets
        self.readiness = readiness
        self.allowRemoteImages = allowRemoteImages
        super.init()
    }

    /// Loads the template in a brand-new page so its WebContent process is already booted before
    /// the next export asks for a page. Returns whether the template finished loading.
    func warmUp(theme: PreviewTheme) async -> Bool {
        // The network rules go on before the page loads, as in `DocumentExporter.prepare`.
        guard let rules = try? await PreviewContentRules.ruleList(allowRemoteImages: allowRemoteImages) else { return false }
        webView.applyContentRuleList(rules)
        webView.navigationDelegate = self
        let (stream, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        warmUpLoad = continuation
        defer { warmUpLoad = nil }
        let url = PreviewSchemeHandler.pageURL(theme: theme, allowRemoteImages: allowRemoteImages)
        guard webView.load(URLRequest(url: url)) != nil else { return false }
        do {
            try await withExportDeadline(.now + .seconds(5), timeoutError: WarmUpTimeout()) {
                for try await _ in stream { return }
                throw CancellationError()
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        warmUpLoad?.yield()
        warmUpLoad?.finish()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        warmUpLoad?.finish(throwing: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        warmUpLoad?.finish(throwing: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        warmUpLoad?.finish(throwing: URLError(.cancelled))
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url
        let isTemplate = url?.scheme == PreviewSchemeHandler.scheme
            && url?.host == PreviewSchemeHandler.pageURL.host
            && url?.path == PreviewSchemeHandler.pageURL.path
            && navigationAction.navigationType == .other
        decisionHandler(isTemplate && warmUpLoad != nil ? .allow : .cancel)
    }
}

/// Keeps at most one pre-warmed spare `ExportPage` ready for the next file export.
@MainActor
final class ExportPagePool {
    static let shared = ExportPagePool()

    private let defaults: UserDefaults
    private var pending: (allowRemoteImages: Bool, page: Task<ExportPage?, Never>)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Fallback switch controlled by `DocumentExporter.reusesExportPageKey`: absent or `true`
    /// pre-warms a spare page for the next export; `false` builds every page on demand.
    var isEnabled: Bool {
        defaults.object(forKey: DocumentExporter.reusesExportPageKey) == nil
            ? true
            : defaults.bool(forKey: DocumentExporter.reusesExportPageKey)
    }

    var spare: Task<ExportPage?, Never>? { pending?.page }
    var spareAllowsRemoteImages: Bool? { pending?.allowRemoteImages }

    func take(allowRemoteImages: Bool) async -> ExportPage? {
        guard isEnabled else {
            pending?.page.cancel()
            pending = nil
            return nil
        }
        guard let entry = pending else { return nil }
        pending = nil
        guard entry.allowRemoteImages == allowRemoteImages else {
            entry.page.cancel()
            return nil
        }
        return await entry.page.value
    }

    func prepareSpare(theme: PreviewTheme, allowRemoteImages: Bool) {
        guard isEnabled else {
            pending?.page.cancel()
            pending = nil
            return
        }
        pending?.page.cancel()
        let task = Task<ExportPage?, Never> {
            guard !Task.isCancelled else { return nil }
            let page = ExportPage(allowRemoteImages: allowRemoteImages)
            guard await page.warmUp(theme: theme), !Task.isCancelled else { return nil }
            return page
        }
        pending = (allowRemoteImages, task)
    }
}
#endif
