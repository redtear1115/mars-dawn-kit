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

/// The reusable offscreen WebKit page behind `DocumentExporter`.
///
/// Building a `WKWebView` and booting its WebContent process is the expensive part of an export.
/// `ExportPage` keeps the web view, asset scheme handler and readiness bridge together so a
/// completed file export can reset and park the page for the next export.
@MainActor
final class ExportPage: NSObject, WKNavigationDelegate {
    private struct ResetTimeout: Error {}

    let webView: PreviewWKWebView
    let assets: DocumentAssetSchemeHandler
    let readiness: ReadinessRelay
    let allowRemoteImages: Bool

    /// Waiting for `reset`'s navigation; nil otherwise, and then nothing may navigate.
    private var resetLoad: AsyncThrowingStream<Void, Error>.Continuation?

    init(allowRemoteImages: Bool) {
        let assets = DocumentAssetSchemeHandler()
        let readiness = ReadinessRelay()
        let configuration = PreviewWebView.makeConfiguration(assets: assets)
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

    /// The explicit reset between two documents: forgets the document's folder and navigates to a
    /// fresh template, so the next export gets a new DOM and a new JavaScript realm. Returns
    /// whether the page is good to reuse.
    func reset(theme: PreviewTheme) async -> Bool {
        assets.baseDirectory = nil
        assets.scopeRoot = nil
        readiness.clear()
        webView.navigationDelegate = self
        let (stream, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        resetLoad = continuation
        defer { resetLoad = nil }
        let url = PreviewSchemeHandler.pageURL(theme: theme, allowRemoteImages: allowRemoteImages)
        guard webView.load(URLRequest(url: url)) != nil else { return false }
        do {
            try await withExportDeadline(.now + .seconds(5), timeoutError: ResetTimeout()) {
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
        resetLoad?.yield()
        resetLoad?.finish()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        resetLoad?.finish(throwing: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        resetLoad?.finish(throwing: error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        resetLoad?.finish(throwing: URLError(.cancelled))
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
        decisionHandler(isTemplate && resetLoad != nil ? .allow : .cancel)
    }
}

/// Keeps at most one warm `ExportPage` parked between file exports.
@MainActor
final class ExportPagePool {
    static let shared = ExportPagePool()

    private let defaults: UserDefaults
    private var parked: (page: ExportPage, reset: Task<Bool, Never>)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Fallback switch controlled by `DocumentExporter.reusesExportPageKey`: absent or `true`
    /// reuses the parked page; `false` builds a fresh page for every export.
    var isEnabled: Bool {
        defaults.object(forKey: DocumentExporter.reusesExportPageKey) == nil
            ? true
            : defaults.bool(forKey: DocumentExporter.reusesExportPageKey)
    }

    var parkedReset: Task<Bool, Never>? { parked?.reset }
    var parkedPage: ExportPage? { parked?.page }

    func take(allowRemoteImages: Bool) async -> ExportPage? {
        guard isEnabled else {
            parked?.reset.cancel()
            parked = nil
            return nil
        }
        guard let entry = parked else { return nil }
        parked = nil
        guard entry.page.allowRemoteImages == allowRemoteImages else {
            entry.reset.cancel()
            return nil
        }
        let ready = await entry.reset.value
        return ready ? entry.page : nil
    }

    func park(_ page: ExportPage, theme: PreviewTheme) {
        guard isEnabled else { return }
        parked?.reset.cancel()
        let reset = Task { await page.reset(theme: theme) }
        parked = (page, reset)
    }
}
#endif
