import AppKit
import Foundation
import PDFKit
import Testing
@testable import BerryUI

/// Draws diagrams through `MermaidRenderer` with the bundled page and
/// mermaid.min.js. Each test makes its own renderer so caches and web views
/// do not carry over between tests.
@MainActor
@Suite("Mermaid renderer", .serialized)
struct MermaidRendererTests {
    /// Longer than the app's limit: these tests check drawings, not the
    /// watchdog, and a loaded test machine can take seconds to load the page.
    static let jobLimit: Duration = .seconds(240)

    static let flowchart = """
    flowchart LR
      A[Orders] --> B{Paid?}
      B -->|yes| C[Ship]
      B -->|no| D[Remind]
    """

    @Test func renderReturnsSVGAndPDFForValidSource() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        let rendering = try await renderer.render(source: Self.flowchart, isDark: false)
        #expect(rendering.svg.hasPrefix("<svg"))
        #expect(rendering.diagramType == "flowchart-v2")
        #expect(rendering.size.width > 100 && rendering.size.height > 24)
        let document = try #require(PDFDocument(data: rendering.pdf))
        #expect(document.pageCount == 1)
        let bounds = try #require(document.page(at: 0)).bounds(for: .mediaBox)
        #expect(abs(bounds.width - rendering.size.width) < 1)
        #expect(abs(bounds.height - rendering.size.height) < 1)
        // The labels are real text in the PDF, laid out in a web view that is
        // never in a window.
        let text = document.string ?? ""
        for label in ["Orders", "Paid?", "Ship", "Remind"] {
            #expect(text.contains(label), "\(label) missing from \(text)")
        }
    }

    /// A diagram wider and taller than the renderer's web view is drawn and
    /// put into the PDF whole.
    @Test func diagramLargerThanTheViewIsNotCut() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        let chain = (0..<40).map { "N\($0)[Table number \($0)]" }.joined(separator: " --> ")
        let rendering = try await renderer.render(source: "flowchart LR\n  \(chain)", isDark: false)
        #expect(rendering.size.width > 1600)
        let document = try #require(PDFDocument(data: rendering.pdf))
        let bounds = try #require(document.page(at: 0)).bounds(for: .mediaBox)
        #expect(abs(bounds.width - rendering.size.width) < 1)
        let text = document.string ?? ""
        #expect(text.contains("Table number 0"))
        #expect(text.contains("Table number 39"))
    }

    /// A diagram wider than `maximumSide` is scaled down to fit it, not cut:
    /// the last node of a 500-edge chain is still in the PDF.
    @Test func diagramLargerThanTheMaximumIsScaledNotCut() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        let chain = (0..<500).map { "  E\($0) --> E\($0 + 1)" }.joined(separator: "\n")
        let rendering = try await renderer.render(source: "flowchart LR\n" + chain, isDark: false)
        #expect(rendering.size.width == MermaidRenderer.maximumSide)
        let document = try #require(PDFDocument(data: rendering.pdf))
        let bounds = try #require(document.page(at: 0)).bounds(for: .mediaBox)
        #expect(abs(bounds.width - rendering.size.width) < 1)
        let text = document.string ?? ""
        #expect(text.contains("E0"))
        #expect(text.contains("E500"), "the end of the chain is cut off")
    }

    /// A gantt chart takes its width from the element around it. The page
    /// gives that element a fixed width, so the chart is not squeezed into
    /// the few points an empty element has.
    @Test func ganttIsLaidOutAtAReadableWidth() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        let rendering = try await renderer.render(source: MermaidCorpusTests.fixture("a-gantt").source, isDark: false)
        #expect(rendering.size.width >= 600, "\(rendering.size)")
    }

    /// Mermaid's parse error quotes the source around the failure point, so
    /// it is returned as a string for a SwiftUI `Text`, and the page keeps
    /// no element built from it.
    @Test func parseErrorIsReturnedAsPlainText() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        let result = await renderer.result(source: "flowchart LR\n  A --> <img src=\"about:blank\">", isDark: false)
        guard case .failure(.invalidSource(let message)) = result else {
            Issue.record("expected a parse error, got \(result)")
            return
        }
        #expect(message.contains("<img"))
        let images = try await renderer.renderer.run { page in
            try await page.callAsyncJavaScript("return document.querySelectorAll('img').length") as? Int
        }
        #expect(images == 0)
    }

    @Test func missingAssetReportsErrorInsteadOfBlank() async throws {
        var files = MermaidRenderer.bundledFiles
        files["mermaid.min.js"] = .some(nil)
        let missing = MermaidRenderer(files: files, timeout: Self.jobLimit)
        #expect(await missing.result(source: Self.flowchart, isDark: false) == .failure(.rendererMissing))
        #expect(missing.renderer.webViewsCreated == 0)
    }

    /// A mermaid.min.js that is not the one `mermaid-version.txt` records is
    /// not run.
    @Test func scriptThatDiffersFromTheRecordIsNotRun() async throws {
        let record = FileManager.default.temporaryDirectory.appendingPathComponent("mermaid-record-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: record) }
        try Data("version 11.17.2\nsha256 \(String(repeating: "0", count: 64))\n".utf8).write(to: record)
        let renderer = MermaidRenderer(scriptRecord: record, timeout: Self.jobLimit)
        #expect(await renderer.result(source: Self.flowchart, isDark: false) == .failure(.rendererMissing))
        #expect(renderer.renderer.webViewsCreated == 0)
    }

    @Test func bundledRecordNamesTheBundledScript() throws {
        let record = try #require(berryModuleBundle.url(forResource: "mermaid-version", withExtension: "txt"))
        #expect(MermaidRenderer.recordedDigest(in: record)?.count == 64)
    }

    @Test func renderSizeIsClampedToSaneRange() {
        #expect(MermaidRenderer.clampedSize(width: 5, height: 30_000) == CGSize(width: 24, height: 20_000))
        #expect(MermaidRenderer.clampedSize(width: 640, height: 480) == CGSize(width: 640, height: 480))
        #expect(MermaidRenderer.clampedSize(width: .nan, height: 10) == nil)
        #expect(MermaidRenderer.clampedSize(width: 10, height: .infinity) == nil)
    }

    @Test func cacheServesRepeatRenderWithoutWebView() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        let first = try await renderer.render(source: Self.flowchart, isDark: false)
        let again = try await renderer.render(source: Self.flowchart, isDark: false)
        #expect(first == again)
        #expect(renderer.renderCount == 1)
        #expect(renderer.image(source: Self.flowchart, isDark: false) != nil)

        // A failure is kept too, so a broken source is not drawn on every
        // view update; forgetting it draws again.
        let broken = "flowchart LR\n  A -->"
        _ = await renderer.result(source: broken, isDark: false)
        _ = await renderer.result(source: broken, isDark: false)
        #expect(renderer.renderCount == 2)
        renderer.forget(source: broken, isDark: false)
        _ = await renderer.result(source: broken, isDark: false)
        #expect(renderer.renderCount == 3)

        // The appearance is part of the key.
        _ = try await renderer.render(source: Self.flowchart, isDark: true)
        #expect(renderer.renderCount == 4)
    }

    /// Two views asking for the same diagram at once share one drawing.
    @Test func concurrentRequestsShareOneRender() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        let one = Task { await renderer.result(source: Self.flowchart, isDark: false) }
        let two = Task { await renderer.result(source: Self.flowchart, isDark: false) }
        let (first, second) = (await one.value, await two.value)
        #expect(first == second)
        #expect(renderer.renderCount == 1)
    }

    /// Many diagrams, one web view.
    @Test func manyDiagramsShareOneWebView() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        for index in 0..<5 {
            _ = try await renderer.render(source: "flowchart LR\n  A\(index) --> B\(index)", isDark: false)
        }
        #expect(renderer.renderer.webViewsCreated == 1)
    }

    /// After the content process exits, the next diagram is drawn from its
    /// source in a new web view.
    @Test func contentProcessTerminationRerendersFromStoredSource() async throws {
        let renderer = MermaidRenderer(timeout: Self.jobLimit)
        _ = try await renderer.render(source: Self.flowchart, isDark: false)
        let webView = try #require(renderer.renderer.webView)
        renderer.renderer.webViewWebContentProcessDidTerminate(webView)
        renderer.forget(source: Self.flowchart, isDark: false)
        let again = try await renderer.render(source: Self.flowchart, isDark: false)
        #expect(again.diagramType == "flowchart-v2")
        #expect(renderer.renderer.webViewsCreated == 2)
    }

    @Test func timeoutIsReportedAndCached() async throws {
        let renderer = MermaidRenderer(timeout: .milliseconds(1))
        #expect(await renderer.result(source: Self.flowchart, isDark: false) == .failure(.timedOut))
        #expect(MermaidRenderError.timedOut.message == "Diagram took too long to render")
    }
}
