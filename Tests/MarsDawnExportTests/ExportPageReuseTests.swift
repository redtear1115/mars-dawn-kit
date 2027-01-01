#if os(macOS)
import AppKit
import Foundation
import PDFKit
import Testing
import WebKit
@testable import MarsDawnExport
@testable import MarsDawnKit

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ExportPageReuseTests {
    private struct PoolFixture {
        let pool: ExportPagePool
        let defaults: UserDefaults
        let suiteName: String

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    private func makePool() throws -> PoolFixture {
        let suiteName = "dev.southern-light.marsdawn-kit.export-page-reuse.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return PoolFixture(pool: ExportPagePool(defaults: defaults), defaults: defaults, suiteName: suiteName)
    }

    private func makeTempDirectory(_ label: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("marsdawn-page-reuse-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func png(width: Int, height: Int, color: NSColor = .red) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        for y in 0..<height {
            for x in 0..<width {
                rep.setColor(color, atX: x, y: y)
            }
        }
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    /// A reused page paginates as a fresh one does, in every layout, although the export before it
    /// was laid out at another width. Compared per page, with the bookmarks and links.
    @Test(arguments: [ExportLayout.document, .manual, .handout])
    func aReusedPagePrintsWhatAFreshPagePrints(_ layout: ExportLayout) async throws {
        let reusing = try makePool()
        defer { reusing.cleanup() }
        let fresh = try makePool()
        defer { fresh.cleanup() }
        fresh.defaults.set(false, forKey: DocumentExporter.reusesExportPageKey)
        let directory = try makeTempDirectory("same-\(layout)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let filler = String(repeating: "A paragraph of ordinary text that wraps over several lines. ", count: 12)
        let markdown = (1...6).map { chapter in
            """
            # Chapter \(chapter)

            [Back to the first](#chapter-1), a note[^n\(chapter)] and $x_\(chapter)^2$.

            \(filler)

            ## Section \(chapter)

            ```mermaid
            flowchart LR
              A\(chapter) --> B
            ```

            \(filler)

            [^n\(chapter)]: Note \(chapter).

            """
        }.joined(separator: "\n")

        var views: [PreviewWKWebView] = []
        func export(_ name: String, _ layout: ExportLayout, _ pool: ExportPagePool) async throws -> [String] {
            let url = directory.appendingPathComponent(name)
            _ = try await DocumentExporter.exportPDF(
                markdown: markdown, to: url, theme: .dawn, baseDirectory: nil, allowRemoteImages: false,
                layout: layout, inspect: { views.append($0.webView) }, pool: pool
            )
            return Self.description(of: try #require(PDFDocument(url: url)))
        }

        let expected = try await export("fresh.pdf", layout, fresh.pool)
        // Warm the page with another layout, so the reused view starts at another width.
        _ = try await export("warm.pdf", layout == .document ? .handout : .document, reusing.pool)
        let actual = try await export("reused.pdf", layout, reusing.pool)

        #expect(views.count == 3)
        #expect(views[1] === views[2])
        #expect(views[0] !== views[2])
        #expect(expected.count > 3)
        #expect(actual == expected)
    }

    /// One entry per page (its text and where its links go), then one per bookmark.
    private static func description(of document: PDFDocument) -> [String] {
        func target(_ destination: PDFDestination?) -> String {
            destination?.page.map { "page \(document.index(for: $0))" } ?? "none"
        }
        var lines = (0..<document.pageCount).compactMap { document.page(at: $0) }.map { page in
            let links = page.annotations.filter { $0.type == "Link" }
                .map { $0.url?.absoluteString ?? target($0.destination) }
            return (page.string ?? "") + "\nlinks: " + links.joined(separator: ", ")
        }
        func walk(_ outline: PDFOutline) {
            for index in 0..<outline.numberOfChildren {
                guard let child = outline.child(at: index) else { continue }
                lines.append("bookmark \(child.label ?? "") -> " + target(child.destination))
                walk(child)
            }
        }
        if let root = document.outlineRoot { walk(root) }
        return lines
    }

    @Test func twoExportsReuseOneWebView() async throws {
        let fixture = try makePool()
        defer { fixture.cleanup() }
        let directory = try makeTempDirectory("reuse")
        defer { try? FileManager.default.removeItem(at: directory) }

        var retainedViews: [PreviewWKWebView] = []
        var ids: [ObjectIdentifier] = []

        _ = try await DocumentExporter.exportPDF(
            markdown: "# First\n\nAlpha.",
            to: directory.appendingPathComponent("a.pdf"),
            theme: .dawn,
            baseDirectory: nil,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
            },
            pool: fixture.pool
        )
        _ = try await DocumentExporter.exportPDF(
            markdown: "# Second\n\nBeta.",
            to: directory.appendingPathComponent("b.pdf"),
            theme: .dawn,
            baseDirectory: nil,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
            },
            pool: fixture.pool
        )

        #expect(retainedViews.count == 2)
        #expect(ids[0] == ids[1])
        #expect(fixture.pool.parkedPage?.webView === retainedViews[1])
    }

    @Test func parkedPageResetClearsDocumentStateAndAssets() async throws {
        let fixture = try makePool()
        defer { fixture.cleanup() }
        let dirA = try makeTempDirectory("leak-a")
        defer { try? FileManager.default.removeItem(at: dirA) }
        try Self.png(width: 16, height: 16, color: .red).write(to: dirA.appendingPathComponent("pic.png"))

        var retainedViews: [PreviewWKWebView] = []
        var loadedWidth: Int?

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Doc A\n\n![](pic.png)\n",
            to: dirA.appendingPathComponent("a.pdf"),
            theme: .dawn,
            baseDirectory: dirA,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                loadedWidth = try await exporter.webView.evaluateJavaScript(
                    "document.images.length > 0 ? document.images[0].naturalWidth : -1"
                ) as? Int
                _ = try await exporter.webView.evaluateJavaScript("""
                (() => {
                  window.__leak = 1;
                  document.documentElement.classList.add("md-leak-class");
                  const style = document.createElement("style");
                  style.id = "md-leak-style";
                  style.textContent = "body { opacity: 0.99; }";
                  document.head.append(style);
                  return 0;
                })()
                """)
            },
            pool: fixture.pool
        )

        #expect(loadedWidth == 16)
        let reset = try #require(fixture.pool.parkedReset)
        let parked = try #require(fixture.pool.parkedPage)
        #expect(await reset.value)
        #expect(parked.assets.baseDirectory == nil)
        #expect(parked.assets.scopeRoot == nil)

        let leakType = try await parked.webView.evaluateJavaScript("typeof window.__leak") as? String
        let childCount = try await parked.webView.evaluateJavaScript(
            "document.getElementById('content') ? document.getElementById('content').childNodes.length : -1"
        ) as? Int
        let hasClass = try await parked.webView.evaluateJavaScript(
            "document.documentElement.classList.contains('md-leak-class')"
        ) as? Bool
        let hasStyle = try await parked.webView.evaluateJavaScript(
            "document.getElementById('md-leak-style') !== null"
        ) as? Bool

        #expect(leakType == "undefined")
        #expect(childCount == 0)
        #expect(hasClass == false)
        #expect(hasStyle == false)
        #expect(retainedViews.count == 1)
    }

    @Test func reusedViewLoadsEachFoldersOwnImageAndNeverShowsStaleImages() async throws {
        let fixture = try makePool()
        defer { fixture.cleanup() }
        let dirA = try makeTempDirectory("img-a")
        let dirB = try makeTempDirectory("img-b")
        let dirC = try makeTempDirectory("img-c")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
            try? FileManager.default.removeItem(at: dirC)
        }
        try Self.png(width: 16, height: 16, color: .red).write(to: dirA.appendingPathComponent("pic.png"))
        try Self.png(width: 37, height: 21, color: .blue).write(to: dirB.appendingPathComponent("pic.png"))

        var retainedViews: [PreviewWKWebView] = []
        var ids: [ObjectIdentifier] = []
        var widthA: Int?
        var widthB: Int?
        var textB = ""
        var loadedCountC: Int?
        var textC = ""

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Alpha Only\n\n![](pic.png)\n",
            to: dirA.appendingPathComponent("a.pdf"),
            theme: .dawn,
            baseDirectory: dirA,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
                widthA = try await exporter.webView.evaluateJavaScript(
                    "document.images.length > 0 ? document.images[0].naturalWidth : -1"
                ) as? Int
            },
            pool: fixture.pool
        )

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Beta Only\n\n![](pic.png)\n",
            to: dirB.appendingPathComponent("b.pdf"),
            theme: .dawn,
            baseDirectory: dirB,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
                widthB = try await exporter.webView.evaluateJavaScript(
                    "document.images.length > 0 ? document.images[0].naturalWidth : -1"
                ) as? Int
                textB = try await exporter.webView.evaluateJavaScript(
                    "document.getElementById('content')?.textContent ?? ''"
                ) as? String ?? ""
            },
            pool: fixture.pool
        )

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Gamma Only\n\n![](pic.png)\n",
            to: dirC.appendingPathComponent("c.pdf"),
            theme: .dawn,
            baseDirectory: dirC,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
                loadedCountC = try await exporter.webView.evaluateJavaScript(
                    "[...document.images].filter((img) => img.naturalWidth > 0).length"
                ) as? Int
                textC = try await exporter.webView.evaluateJavaScript(
                    "document.getElementById('content')?.textContent ?? ''"
                ) as? String ?? ""
            },
            pool: fixture.pool
        )

        #expect(retainedViews.count == 3)
        #expect(ids[0] == ids[1])
        #expect(ids[1] == ids[2])
        #expect(widthA == 16)
        #expect(widthB == 37)
        #expect(textB.contains("Beta Only"))
        #expect(!textB.contains("Alpha Only"))
        #expect(loadedCountC == 0)
        #expect(textC.contains("Gamma Only"))
        #expect(!textC.contains("Alpha Only"))
        #expect(!textC.contains("Beta Only"))
    }

    @Test func disabledSwitchBuildsFreshViewsAndParksNothing() async throws {
        let fixture = try makePool()
        defer { fixture.cleanup() }
        fixture.defaults.set(false, forKey: DocumentExporter.reusesExportPageKey)
        #expect(!fixture.pool.isEnabled)

        let directory = try makeTempDirectory("disabled")
        defer { try? FileManager.default.removeItem(at: directory) }

        var retainedViews: [PreviewWKWebView] = []
        var ids: [ObjectIdentifier] = []

        _ = try await DocumentExporter.exportPDF(
            markdown: "# One",
            to: directory.appendingPathComponent("a.pdf"),
            theme: .dawn,
            baseDirectory: nil,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
            },
            pool: fixture.pool
        )
        #expect(fixture.pool.parkedPage == nil)
        #expect(fixture.pool.parkedReset == nil)

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Two",
            to: directory.appendingPathComponent("b.pdf"),
            theme: .dawn,
            baseDirectory: nil,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
            },
            pool: fixture.pool
        )

        #expect(retainedViews.count == 2)
        #expect(ids[0] != ids[1])
        #expect(fixture.pool.parkedPage == nil)
        #expect(fixture.pool.parkedReset == nil)
    }

    @Test func failedExportDoesNotParkItsPage() async throws {
        struct InspectFailure: Error {}

        let fixture = try makePool()
        defer { fixture.cleanup() }
        let directory = try makeTempDirectory("failed")
        defer { try? FileManager.default.removeItem(at: directory) }

        var retainedViews: [PreviewWKWebView] = []
        var ids: [ObjectIdentifier] = []

        do {
            _ = try await DocumentExporter.exportPDF(
                markdown: "# Fails",
                to: directory.appendingPathComponent("failed.pdf"),
                theme: .dawn,
                baseDirectory: nil,
                allowRemoteImages: false,
                inspect: { exporter in
                    retainedViews.append(exporter.webView)
                    ids.append(ObjectIdentifier(exporter.webView))
                    throw InspectFailure()
                },
                pool: fixture.pool
            )
            Issue.record("Expected InspectFailure to be thrown")
        } catch is InspectFailure {
        }

        #expect(retainedViews.count == 1)
        #expect(fixture.pool.parkedPage == nil)
        #expect(fixture.pool.parkedReset == nil)

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Succeeds",
            to: directory.appendingPathComponent("ok.pdf"),
            theme: .dawn,
            baseDirectory: nil,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
            },
            pool: fixture.pool
        )

        #expect(retainedViews.count == 2)
        #expect(ids[0] != ids[1])
    }

    @Test func differentAllowRemoteImagesDoesNotReusePage() async throws {
        let fixture = try makePool()
        defer { fixture.cleanup() }
        let directory = try makeTempDirectory("remote-flag")
        defer { try? FileManager.default.removeItem(at: directory) }

        var retainedViews: [PreviewWKWebView] = []
        var ids: [ObjectIdentifier] = []

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Local Only",
            to: directory.appendingPathComponent("local.pdf"),
            theme: .dawn,
            baseDirectory: nil,
            allowRemoteImages: false,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
            },
            pool: fixture.pool
        )

        _ = try await DocumentExporter.exportPDF(
            markdown: "# Remote Allowed",
            to: directory.appendingPathComponent("remote.pdf"),
            theme: .dawn,
            baseDirectory: nil,
            allowRemoteImages: true,
            inspect: { exporter in
                retainedViews.append(exporter.webView)
                ids.append(ObjectIdentifier(exporter.webView))
            },
            pool: fixture.pool
        )

        #expect(retainedViews.count == 2)
        #expect(ids[0] != ids[1])
        #expect(fixture.pool.parkedPage?.allowRemoteImages == true)
    }
}
#endif
