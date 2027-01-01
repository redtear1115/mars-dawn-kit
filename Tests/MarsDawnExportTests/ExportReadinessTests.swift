#if os(macOS)
import Foundation
import Testing
import WebKit
@testable import MarsDawnExport
@testable import MarsDawnKit

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ExportReadinessTests {
    @Test func mathBecomingReadyLaterResolvesOnMutation() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)

        _ = try await exporter.webView.evaluateJavaScript("""
        (() => {
          const span = document.createElement("span");
          span.className = "math-inline";
          span.textContent = "x";
          document.getElementById("content").append(span);
          setTimeout(() => span.classList.add("math-done"), 300);
          return 0;
        })()
        """)

        let start = ContinuousClock.now
        try await exporter.waitForContent(until: start + .seconds(10))
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(250))
        #expect(elapsed < .seconds(3))
    }

    @Test func diagramBecomingReadyLaterResolvesOnMutation() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)

        _ = try await exporter.webView.evaluateJavaScript("""
        (() => {
          const block = document.createElement("div");
          block.className = "mermaid-block";
          block.setAttribute("data-line", "1");
          document.getElementById("content").append(block);
          setTimeout(() => block.classList.add("rendered"), 300);
          return 0;
        })()
        """)

        let start = ContinuousClock.now
        try await exporter.waitForContent(until: start + .seconds(10))
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(250))
        #expect(elapsed < .seconds(3))
    }

    @Test func alreadyReadyPageReturnsQuickly() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)

        let start = ContinuousClock.now
        try await exporter.waitForContent(until: start + .seconds(10))
        #expect(start.duration(to: .now) < .seconds(2))
    }

    @Test func neverReadyPageTimesOutNearDeadline() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)

        _ = try await exporter.webView.evaluateJavaScript("""
        (() => {
          const span = document.createElement("span");
          span.className = "math-inline";
          span.textContent = "x";
          document.getElementById("content").append(span);
          return 0;
        })()
        """)

        let start = ContinuousClock.now
        do {
            try await exporter.waitForContent(until: start + .milliseconds(600))
            Issue.record("Expected contentTimedOut, but waitForContent returned")
        } catch DocumentExporter.ExportError.contentTimedOut {
        } catch {
            Issue.record("Expected contentTimedOut, got \(error)")
        }
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(500))
        #expect(elapsed < .seconds(3))
    }

    @Test func readinessCheckErrorFailsBeforeDeadline() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)

        _ = try await exporter.webView.evaluateJavaScript("""
        (() => {
          document.querySelectorAll = () => { throw new Error("readiness boom"); };
          return 0;
        })()
        """)

        let start = ContinuousClock.now
        do {
            try await exporter.waitForContent(until: start + .seconds(10))
            Issue.record("Expected an error when readiness check throws")
        } catch DocumentExporter.ExportError.contentTimedOut {
            Issue.record("Expected script error, got contentTimedOut")
        } catch let error as ExportPageScriptError {
            #expect(error.message.contains("readiness boom"))
        } catch {
            Issue.record("Expected ExportPageScriptError, got \(error)")
        }
        #expect(start.duration(to: .now) < .seconds(3))
    }

    @Test func messageWithWrongTokenDoesNotResolveWait() async throws {
        let exporter = DocumentExporter(baseDirectory: nil, allowRemoteImages: false)
        try await exporter.prepare(markdown: "Text.", theme: .dawn)

        _ = try await exporter.webView.evaluateJavaScript("""
        (() => {
          const span = document.createElement("span");
          span.className = "math-inline";
          span.textContent = "x";
          document.getElementById("content").append(span);
          setTimeout(() => {
            window.webkit.messageHandlers.exportReady.postMessage({ token: "other" });
          }, 100);
          return 0;
        })()
        """)

        let start = ContinuousClock.now
        do {
            try await exporter.waitForContent(until: start + .milliseconds(600))
            Issue.record("Expected contentTimedOut, but wrong token resolved waitForContent")
        } catch DocumentExporter.ExportError.contentTimedOut {
        } catch {
            Issue.record("Expected contentTimedOut, got \(error)")
        }
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .milliseconds(500))
        #expect(elapsed < .seconds(3))
    }
}
#endif
