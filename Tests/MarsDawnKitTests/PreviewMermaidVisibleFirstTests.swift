#if os(macOS)
import AppKit
import Foundation
import Testing
import WebKit
@testable import MarsDawnKit

@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct PreviewMermaidVisibleFirstTests {
    private func loadedPreview(height: CGFloat = 600) async throws -> PreviewWKWebView {
        let webView = PreviewWKWebView(
            frame: NSRect(x: 0, y: 0, width: 600, height: height),
            configuration: PreviewWebView.makeConfiguration()
        )
        webView.applyContentRuleList(try await PreviewContentRules.ruleList(allowRemoteImages: false))
        #expect(webView.load(URLRequest(url: PreviewSchemeHandler.pageURL(theme: .dawn))) != nil)
        let deadline = ContinuousClock.now + .seconds(20)
        while webView.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!webView.isLoading)
        return webView
    }

    private func tallDocument(diagramCount: Int) -> String {
        let spacer = (0..<18).map { "Spacer paragraph \($0) with enough height to separate diagrams across viewports." }
            .joined(separator: "\n\n")
        return (0..<diagramCount).map { index in
            """
            ## Section \(index)

            \(spacer)

            ```mermaid
            flowchart LR
              N\(index)A[Node \(index)A] --> N\(index)B[Node \(index)B]
              N\(index)B --> N\(index)C[Node \(index)C]
            ```
            """
        }.joined(separator: "\n\n") + "\n\n" + spacer + "\n"
    }

    private struct OrderRun {
        let order: [Int]
        let rendered: Int
        let loading: Bool
        let targetVisible: Bool
        let firstAbove: Bool
    }

    private func runAndRecordOrder(
        markdown: String,
        scrollToIndex: Int,
        in webView: PreviewWKWebView
    ) async throws -> OrderRun {
        let html = MarkdownRenderer.render(markdown)
        let lineCount = markdown.split(separator: "\n", omittingEmptySubsequences: false).count
        let raw = try await webView.callAsyncJavaScript(
            """
            const order = [];
            const root = document.getElementById("content");
            const observer = new MutationObserver((mutations) => {
              const blocks = [...root.querySelectorAll(".mermaid-block")];
              for (const mutation of mutations) {
                for (const node of mutation.addedNodes) {
                  if (node.nodeType === 1 && node.classList.contains("mermaid-output")) {
                    const idx = blocks.indexOf(mutation.target);
                    if (idx >= 0) order.push(idx);
                  }
                }
              }
            });
            observer.observe(root, { childList: true, subtree: true });
            MarsDawn.update(html, lineCount);
            const blocks = [...root.querySelectorAll(".mermaid-block")];
            blocks[targetIndex].scrollIntoView({ block: "center" });
            const targetRect = blocks[targetIndex].getBoundingClientRect();
            const firstRect = blocks[0].getBoundingClientRect();
            const targetVisible = targetRect.height > 0 && targetRect.bottom > 0 && targetRect.top < window.innerHeight;
            const firstAbove = firstRect.bottom <= 0;
            await MarsDawn.idle();
            observer.disconnect();
            return {
              order,
              rendered: root.querySelectorAll(".mermaid-block.rendered svg").length,
              loading: document.documentElement.classList.contains("mermaid-loading"),
              targetVisible,
              firstAbove,
            };
            """,
            arguments: ["html": html, "lineCount": lineCount, "targetIndex": scrollToIndex],
            contentWorld: .page
        )
        let dict = try #require(raw as? [String: Any])
        return OrderRun(
            order: try #require(dict["order"] as? [Int]),
            rendered: try #require(dict["rendered"] as? Int),
            loading: try #require(dict["loading"] as? Bool),
            targetVisible: try #require(dict["targetVisible"] as? Bool),
            firstAbove: try #require(dict["firstAbove"] as? Bool)
        )
    }

    @Test func defaultModeRendersInDocumentOrderWhenScrolledToMiddle() async throws {
        let webView = try await loadedPreview()
        let count = 6
        let run = try await runAndRecordOrder(markdown: tallDocument(diagramCount: count), scrollToIndex: 4, in: webView)

        #expect(run.targetVisible, "positive control: target diagram is in the viewport")
        #expect(run.firstAbove, "positive control: first diagram is above the viewport")
        #expect(run.order == Array(0..<count))
        #expect(run.rendered == count)
        #expect(!run.loading)
    }

    @Test func visibleFirstRendersViewportDiagramFirstThenAllOthers() async throws {
        let webView = try await loadedPreview()
        _ = try await webView.evaluateJavaScript(PreviewWebView.visibleFirstDiagramsScript)

        let count = 6
        let run = try await runAndRecordOrder(markdown: tallDocument(diagramCount: count), scrollToIndex: 4, in: webView)

        #expect(run.targetVisible, "positive control: target diagram is in the viewport")
        #expect(run.firstAbove, "positive control: first diagram is above the viewport")
        #expect(run.order.first == 4, "visible diagram must render first; got \(run.order)")
        #expect(run.order.count == count)
        #expect(Set(run.order) == Set(0..<count))
        #expect(run.rendered == count)
        #expect(!run.loading)
    }

    @Test func exportModeOverridesVisibleFirstToKeepDocumentOrder() async throws {
        let webView = try await loadedPreview()
        _ = try await webView.evaluateJavaScript("window.MarsDawn && MarsDawn.setExportMode();")
        _ = try await webView.evaluateJavaScript(PreviewWebView.visibleFirstDiagramsScript)

        let count = 6
        let run = try await runAndRecordOrder(markdown: tallDocument(diagramCount: count), scrollToIndex: 4, in: webView)

        #expect(run.targetVisible, "positive control: target diagram is in the viewport")
        #expect(run.firstAbove, "positive control: first diagram is above the viewport")
        #expect(run.order == Array(0..<count))
        #expect(run.rendered == count)
        #expect(!run.loading)
    }

    @Test func invalidDiagramInVisibleFirstModeKeepsMappedErrorLine() async throws {
        let webView = try await loadedPreview()
        _ = try await webView.evaluateJavaScript(PreviewWebView.visibleFirstDiagramsScript)

        // Opening fence on line 3, invalid diagram line 2 -> mapped document line 5.
        let markdown = """
        Before.

        ```mermaid
        flowchart LR
          this is not valid INVALIDSRC02 (((
        ```

        After.

        ```mermaid
        flowchart LR
          A[Good] --> B
        ```
        """
        _ = try await webView.evaluateJavaScript(
            PreviewWebView.updateScript(html: MarkdownRenderer.render(markdown), lineCount: 20)
        )
        _ = try? await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)

        let raw = try await webView.callAsyncJavaScript(
            """
            const blocks = document.querySelectorAll("#content .mermaid-block");
            const note = blocks[0].querySelector(".mermaid-error");
            return {
              error: blocks[0].classList.contains("error"),
              docLine: note ? note.getAttribute("data-doc-line") : null,
              validSVG: blocks[1].querySelectorAll(".mermaid-output svg").length,
            };
            """,
            contentWorld: .page
        )
        let state = try #require(raw as? [String: Any])
        #expect(state["error"] as? Bool == true)
        #expect(state["docLine"] as? String == "5")
        #expect(state["validSVG"] as? Int == 1)
    }

    @Test func diagramAboveViewportPreservesVisibleAnchorPosition() async throws {
        let webView = try await loadedPreview()
        _ = try await webView.evaluateJavaScript(PreviewWebView.visibleFirstDiagramsScript)

        let edges = (0..<20).map { "  A\($0)[Step \($0)] --> A\($0 + 1)[Step \($0 + 1)]" }.joined(separator: "\n")
        let spacerAbove = (0..<24).map { "Paragraph above anchor \($0)." }.joined(separator: "\n\n")
        let spacerBelow = (0..<30).map { "Paragraph below anchor \($0)." }.joined(separator: "\n\n")
        let markdown = """
        ```mermaid
        flowchart TD
        \(edges)
        ```

        \(spacerAbove)

        ANCHOR_SENTINEL_PARAGRAPH

        \(spacerBelow)
        """
        let html = MarkdownRenderer.render(markdown)
        let lineCount = markdown.split(separator: "\n", omittingEmptySubsequences: false).count

        let raw = try await webView.callAsyncJavaScript(
            """
            MarsDawn.update(html, lineCount);
            const root = document.getElementById("content");
            const diagram = root.querySelector(".mermaid-block");
            const anchor = [...root.querySelectorAll("p")].find((p) => p.textContent.includes("ANCHOR_SENTINEL_PARAGRAPH"));
            window.scrollTo(0, anchor.getBoundingClientRect().top + window.scrollY - 120);
            const diagramAbove = diagram.getBoundingClientRect().bottom <= 0;
            const scrollYBefore = window.scrollY;
            const beforeTop = anchor.getBoundingClientRect().top;
            const beforeHeight = diagram.getBoundingClientRect().height;
            await MarsDawn.idle();
            const afterTop = anchor.getBoundingClientRect().top;
            const afterHeight = diagram.getBoundingClientRect().height;
            return {
              diagramAbove,
              scrollYBefore,
              beforeTop,
              afterTop,
              beforeHeight,
              afterHeight,
              rendered: root.querySelectorAll(".mermaid-block.rendered svg").length,
            };
            """,
            arguments: ["html": html, "lineCount": lineCount],
            contentWorld: .page
        )
        let result = try #require(raw as? [String: Any])
        let diagramAbove = try #require(result["diagramAbove"] as? Bool)
        let scrollYBefore = try #require(result["scrollYBefore"] as? Double)
        let beforeTop = try #require(result["beforeTop"] as? Double)
        let afterTop = try #require(result["afterTop"] as? Double)
        let beforeHeight = try #require(result["beforeHeight"] as? Double)
        let afterHeight = try #require(result["afterHeight"] as? Double)
        let rendered = try #require(result["rendered"] as? Int)

        #expect(diagramAbove, "positive control: diagram is above the viewport")
        #expect(scrollYBefore > 0, "positive control: viewport is scrolled down")
        #expect(rendered == 1)
        #expect(abs(afterHeight - beforeHeight) > 50, "positive control: drawing the diagram changed height above viewport")
        #expect(abs(afterTop - beforeTop) <= 2.0, "anchor shifted from \(beforeTop) to \(afterTop)")
    }

    private struct HeavyDocument {
        let html: String
        let lineCount: Int
        let headingLines: [Int]
    }

    private struct ScrollPreservationRun {
        let renderedAtScroll: Int
        let scrollDelta: Double
        let beforeTop: Double
        let afterTop: Double
        let renderedAfterIdle: Int
        let wrapperScrolled: Bool
    }

    private static let firstVisibleChildJS = """
    const firstVisibleChild = (root) => {
      for (const child of root.children) {
        if (child.getBoundingClientRect().bottom > 0) return child;
      }
      return null;
    };
    """

    private func loadedVisibleFirstPreview(height: CGFloat = 600) async throws -> PreviewWKWebView {
        let webView = try await loadedPreview(height: height)
        _ = try await webView.evaluateJavaScript(PreviewWebView.visibleFirstDiagramsScript)
        return webView
    }

    private func heavySectionsDocument(sectionCount: Int = 8, nodeCount: Int = 60) -> HeavyDocument {
        var lines: [String] = []
        var headingLines: [Int] = []
        for section in 0..<sectionCount {
            if !lines.isEmpty { lines.append("") }
            headingLines.append(lines.count + 1)
            lines.append("## Heavy Section \(section)")
            for paragraph in 0..<4 {
                lines.append("")
                lines.append("Section \(section) paragraph \(paragraph) with prose separating rendered diagrams.")
            }
            lines.append("")
            lines.append("```mermaid")
            lines.append("flowchart TD")
            for node in 0..<(nodeCount - 1) {
                lines.append("  S\(section)N\(node)[Sec \(section) Node \(node)] --> S\(section)N\(node + 1)[Sec \(section) Node \(node + 1)]")
            }
            lines.append("```")
        }
        let markdown = lines.joined(separator: "\n") + "\n"
        return HeavyDocument(
            html: MarkdownRenderer.render(markdown),
            lineCount: lines.count,
            headingLines: headingLines
        )
    }

    private func parseScrollPreservationRun(_ raw: Any?) throws -> ScrollPreservationRun {
        let dict = try #require(raw as? [String: Any])
        return ScrollPreservationRun(
            renderedAtScroll: try #require(dict["renderedAtScroll"] as? Int),
            scrollDelta: try #require(dict["scrollDelta"] as? Double),
            beforeTop: try #require(dict["beforeTop"] as? Double),
            afterTop: try #require(dict["afterTop"] as? Double),
            renderedAfterIdle: try #require(dict["renderedAfterIdle"] as? Int),
            wrapperScrolled: (dict["wrapperScrolled"] as? Bool) ?? true
        )
    }

    private func assertScrollPreserved(_ run: ScrollPreservationRun, expectedCount: Int) {
        #expect(run.renderedAtScroll < expectedCount, "positive control: scrolled while rendering (\(run.renderedAtScroll)/\(expectedCount))")
        #expect(abs(run.scrollDelta + 700) <= 10, "positive control: user scroll moved ~700px; got \(run.scrollDelta)")
        #expect(run.renderedAfterIdle == expectedCount)
        #expect(abs(run.afterTop - run.beforeTop) <= 2.0, "anchor shifted from \(run.beforeTop) to \(run.afterTop)")
    }

    @Test func userScrollDuringRenderingIsNotSnappedBack() async throws {
        let webView = try await loadedVisibleFirstPreview()
        let doc = heavySectionsDocument()
        let targetLine = Int(Double(doc.lineCount) * 0.75)

        let raw = try await webView.callAsyncJavaScript(
            """
            \(Self.firstVisibleChildJS)
            const root = document.getElementById("content");
            let resolveFirst;
            const firstRendered = new Promise((r) => { resolveFirst = r; });
            const observer = new MutationObserver(() => {
              if (root.querySelector(".mermaid-block.rendered")) {
                observer.disconnect();
                resolveFirst();
              }
            });
            observer.observe(root, { attributes: true, attributeFilter: ["class"], subtree: true });
            MarsDawn.update(html, lineCount);
            MarsDawn.scrollToLine(targetLine, false);
            if (root.querySelector(".mermaid-block.rendered")) {
              observer.disconnect();
              resolveFirst();
            }
            await firstRendered;
            await new Promise((r) => setTimeout(r, 300));
            const renderedAtScroll = root.querySelectorAll(".mermaid-block.rendered").length;
            const scrollYBefore = window.scrollY;
            window.scrollBy(0, -700);
            const scrollDelta = window.scrollY - scrollYBefore;
            const anchor = firstVisibleChild(root);
            const beforeTop = anchor ? anchor.getBoundingClientRect().top : null;
            await MarsDawn.idle();
            const afterTop = anchor ? anchor.getBoundingClientRect().top : null;
            return {
              renderedAtScroll,
              scrollDelta,
              beforeTop,
              afterTop,
              renderedAfterIdle: root.querySelectorAll(".mermaid-block.rendered svg").length,
            };
            """,
            arguments: ["html": doc.html, "lineCount": doc.lineCount, "targetLine": targetLine],
            contentWorld: .page
        )
        assertScrollPreserved(try parseScrollPreservationRun(raw), expectedCount: 8)
    }

    @Test func userScrollJustBeforeACorrectionIsNotSnappedBack() async throws {
        let webView = try await loadedVisibleFirstPreview()
        let doc = heavySectionsDocument()
        let targetLine = Int(Double(doc.lineCount) * 0.75)

        let raw = try await webView.callAsyncJavaScript(
            """
            \(Self.firstVisibleChildJS)
            MarsDawn.preloadMermaid();
            const deadline = performance.now() + 10000;
            while (typeof window.mermaid?.render !== "function") {
              if (performance.now() >= deadline) throw new Error("Timed out waiting for window.mermaid.render");
              await new Promise((r) => setTimeout(r, 20));
            }
            const root = document.getElementById("content");
            const originalRender = window.mermaid.render;
            let calls = 0, wrapperScrolled = false, renderedAtScroll = -1, scrollDelta = 0, scrollToLineAt = 0;
            let anchor = null, beforeTop = null;
            window.mermaid.render = async function (...args) {
              const callIndex = ++calls;
              const result = await originalRender.apply(this, args);
              if (callIndex === 3) {
                const remaining = 150 - (performance.now() - scrollToLineAt);
                if (remaining > 0) await new Promise((r) => setTimeout(r, remaining));
                renderedAtScroll = root.querySelectorAll(".mermaid-block.rendered").length;
                const scrollYBefore = window.scrollY;
                window.scrollBy(0, -700);
                scrollDelta = window.scrollY - scrollYBefore;
                wrapperScrolled = true;
                anchor = firstVisibleChild(root);
                beforeTop = anchor ? anchor.getBoundingClientRect().top : null;
              }
              return result;
            };
            try {
              MarsDawn.update(html, lineCount);
              MarsDawn.scrollToLine(targetLine, false);
              scrollToLineAt = performance.now();
              await MarsDawn.idle();
            } finally {
              window.mermaid.render = originalRender;
            }
            const afterTop = anchor ? anchor.getBoundingClientRect().top : null;
            return {
              wrapperScrolled,
              renderedAtScroll,
              scrollDelta,
              beforeTop,
              afterTop,
              renderedAfterIdle: root.querySelectorAll(".mermaid-block.rendered svg").length,
            };
            """,
            arguments: ["html": doc.html, "lineCount": doc.lineCount, "targetLine": targetLine],
            contentWorld: .page
        )
        let run = try parseScrollPreservationRun(raw)
        #expect(run.wrapperScrolled, "positive control: mermaid.render wrapper scrolled")
        assertScrollPreserved(run, expectedCount: 8)
    }

    @Test func editorSyncSurvivesVisibleFirstRendering() async throws {
        let webView = try await loadedVisibleFirstPreview()
        let doc = heavySectionsDocument()
        let targetLine = doc.headingLines[doc.headingLines.count - 2]

        let raw = try await webView.callAsyncJavaScript(
            """
            MarsDawn.update(html, lineCount);
            MarsDawn.scrollToLine(targetLine, false);
            const scrollYBeforeRender = window.scrollY;
            await MarsDawn.idle();
            const scrollYAfterRender = window.scrollY;
            await new Promise((r) => setTimeout(r, 200));
            const heading = document.querySelector(`#content h2[data-line="${targetLine}"]`);
            document.documentElement.style.overflowAnchor = "none";
            const spacer = document.createElement("div");
            spacer.style.height = "300px";
            document.body.prepend(spacer);
            const topBeforeResize = heading ? heading.getBoundingClientRect().top : null;
            window.dispatchEvent(new Event("resize"));
            const topAfterResize = heading ? heading.getBoundingClientRect().top : null;
            return {
              scrollYBeforeRender,
              scrollYAfterRender,
              topBeforeResize,
              topAfterResize,
              rendered: document.querySelectorAll("#content .mermaid-block.rendered svg").length,
            };
            """,
            arguments: ["html": doc.html, "lineCount": doc.lineCount, "targetLine": targetLine],
            contentWorld: .page
        )
        let result = try #require(raw as? [String: Any])
        let scrollYBeforeRender = try #require(result["scrollYBeforeRender"] as? Double)
        let scrollYAfterRender = try #require(result["scrollYAfterRender"] as? Double)
        let topBeforeResize = try #require(result["topBeforeResize"] as? Double)
        let topAfterResize = try #require(result["topAfterResize"] as? Double)
        let rendered = try #require(result["rendered"] as? Int)

        #expect(rendered == 8)
        #expect(abs(scrollYAfterRender - scrollYBeforeRender) > 100, "positive control: compensation changed scrollY during rendering")
        #expect(abs(topBeforeResize - 300) <= 10, "positive control: heading shifted ~300px before resize; got \(topBeforeResize)")
        #expect(abs(topAfterResize) <= 2.0, "heading should return to top after resize; got \(topAfterResize)")
    }

    @Test func mermaidSVGGateAcceptsRealOutputCorpus() async throws {
        let corpusURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("MarsDawnExportTests/MermaidCorpus", isDirectory: true)

        let entries = try FileManager.default.contentsOfDirectory(
            at: corpusURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let fixtureFolders = entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .filter { $0.lastPathComponent != "mermaid-invalid" }
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("document.md").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        #expect(fixtureFolders.count >= 30, "expected MermaidCorpus fixtures, found \(fixtureFolders.count)")

        let webView = try await loadedPreview(height: 1000)
        for folder in fixtureFolders {
            let name = folder.lastPathComponent
            let markdown = try String(contentsOf: folder.appendingPathComponent("document.md"), encoding: .utf8)
            _ = try await webView.evaluateJavaScript(PreviewWebView.updateScript(html: "", lineCount: 1))
            _ = try await webView.evaluateJavaScript(
                PreviewWebView.updateScript(html: MarkdownRenderer.render(markdown), lineCount: 40)
            )
            _ = try? await webView.callAsyncJavaScript("return await MarsDawn.idle();", contentWorld: .page)

            let raw = try await webView.callAsyncJavaScript(
                "return [...document.querySelectorAll('#content .mermaid-block')].map((b) => b._mdSVG ?? '');",
                contentWorld: .page
            )
            let svgs = try #require(raw as? [String], "\(name): failed to read _mdSVG")
            #expect(!svgs.isEmpty, "\(name): expected at least one mermaid block")
            for (index, svg) in svgs.enumerated() {
                #expect(!svg.isEmpty, "\(name)[\(index)]: diagram produced empty _mdSVG")
                #expect(MermaidSVGGate.accepts(svg), "\(name)[\(index)]: MermaidSVGGate rejected real Mermaid output")
            }
        }
    }
}
#endif
