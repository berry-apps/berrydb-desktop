import AppKit
import PDFKit
import SwiftUI
import Testing
import WebKit
@testable import BerryUI

/// The chat block and the tab show the drawing `MermaidRenderer.shared`
/// made, as a vector image and a `PDFView`, with no web view of their own.
@MainActor
@Suite("Mermaid chat block and tab", .serialized)
struct MermaidViewTests {
    /// The views draw through the shared renderer, whose limit for one
    /// drawing is the app's 10 seconds. A loaded CI runner needed longer, so
    /// the tests give it the limit the other suites use.
    init() {
        MermaidRenderer.shared.renderer.timeout = MermaidRendererTests.jobLimit
    }

    /// A unique source per test, so the shared renderer's cache does not
    /// answer for a diagram another test drew.
    private static func sample() -> String {
        """
        erDiagram
          USER ||--o{ ORDER : places
          ORDER ||--|{ LINE_ITEM : contains
          USER {
            int id
            string email "\(UUID().uuidString.prefix(8))"
          }
        """
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        var found: [T] = []
        if let match = view as? T { found.append(match) }
        for sub in view.subviews { found += views(type, in: sub) }
        return found
    }

    /// Hosts `view` in a window that is never ordered on screen, so no test
    /// puts a window on the developer's display or takes keyboard focus.
    /// The views are pinned to the light appearance, which the tests read
    /// the renderer's cache for; a machine in dark mode would otherwise draw
    /// the dark variant.
    private func host<V: View>(_ view: V, size: NSSize) -> (NSWindow, NSHostingView<some View>) {
        let hosting = NSHostingView(rootView: view.environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    /// The height the block asks for at a width of 500 points, as a
    /// transcript's `VStack` lays it out: the width is given, the height is
    /// the block's own.
    private func height(of source: String) -> CGFloat {
        let controller = NSHostingController(rootView: MermaidBlock(source: source).environment(\.colorScheme, .light))
        return controller.sizeThatFits(in: CGSize(width: 500, height: 100_000)).height
    }

    private func drawn(_ source: String) async throws -> MermaidRendering {
        try await waitUntil(seconds: 150) { MermaidRenderer.shared.cachedResult(source: source, isDark: false) != nil }
        return try #require(try MermaidRenderer.shared.cachedResult(source: source, isDark: false)?.get())
    }

    /// The block's height follows the drawing's size, scaled to the width it
    /// gets, inside a `LazyVStack` like the transcript's. A block first laid
    /// out at zero size used to keep a near-zero height measured by its page.
    @Test func inlineBlockHeightComesFromRenderedSize() async throws {
        let source = Self.sample()
        let block = ScrollView {
            LazyVStack(spacing: 0) { MermaidBlock(source: source) }
        }
        .frame(width: 500, height: 300)
        let (window, hosting) = host(block, size: NSSize(width: 600, height: 400))
        _ = window
        #expect(views(WKWebView.self, in: hosting).isEmpty)

        let rendering = try await drawn(source)
        try await Task.sleep(nanoseconds: 200_000_000)
        hosting.layoutSubtreeIfNeeded()
        let measured = height(of: source)
        let width = min(rendering.size.width, 500 - 16)
        let expected = rendering.size.height * width / rendering.size.width + 16
        #expect(abs(measured - expected) < 2, "height \(measured), expected \(expected) for \(rendering.size)")
        #expect(measured > MermaidBlock.placeholderHeight)
        #expect(views(WKWebView.self, in: hosting).isEmpty)
    }

    /// A block created again for a diagram already drawn, as a transcript
    /// does when it scrolls back, lays out at the drawn size at once instead
    /// of growing under the reader.
    @Test func recreatedBlockLaysOutAtItsDrawnSizeAtOnce() async throws {
        let source = Self.sample()
        _ = try await MermaidRenderer.shared.render(source: source, isDark: false)
        let rendering = try #require(try MermaidRenderer.shared.cachedResult(source: source, isDark: false)?.get())
        let width = min(rendering.size.width, 500 - 16)
        #expect(abs(height(of: source) - (rendering.size.height * width / rendering.size.width + 16)) < 2)
    }

    /// The renderer keeps a bounded number of drawings. A block still on
    /// screen whose drawing was dropped draws it again at its next update
    /// instead of keeping an empty placeholder: the renderer's cache is not
    /// observed, so the block's render task has to notice the gap itself.
    @Test func blockDrawsAgainAfterItsDrawingLeavesTheCache() async throws {
        let source = Self.sample()
        // A transcript passes new closures on each update, which is what
        // makes SwiftUI run the block's body again. The closure uses what it
        // captures: an optimized build drops an unused capture, and the
        // closures of both updates are then the same.
        final class Widths { var seen: [CGFloat] = [] }
        let widths = Widths()
        func block(width: CGFloat) -> AnyView {
            AnyView(MermaidBlock(source: source, onHeightChange: { widths.seen.append(width) })
                .environment(\.colorScheme, .light).frame(width: width))
        }
        let hosting = NSHostingView(rootView: block(width: 500))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        _ = try await drawn(source)

        MermaidRenderer.shared.forget(source: source, isDark: false)
        hosting.rootView = block(width: 501)
        hosting.layoutSubtreeIfNeeded()
        _ = try await drawn(source)
        #expect(MermaidRenderer.shared.cachedResult(source: source, isDark: false) != nil)
    }

    @Test func failedDiagramShowsTheMessageAsText() async throws {
        let source = "flowchart LR\n  A --> <b>\(UUID().uuidString.prefix(8))"
        let (window, hosting) = host(MermaidBlock(source: source).frame(width: 500), size: NSSize(width: 600, height: 400))
        _ = window
        try await waitUntil(seconds: 150) { MermaidRenderer.shared.cachedResult(source: source, isDark: false) != nil }
        guard case .failure(.invalidSource(let message))? = MermaidRenderer.shared.cachedResult(source: source, isDark: false) else {
            Issue.record("expected a parse error")
            return
        }
        #expect(message.contains("<b>"))
        #expect(views(WKWebView.self, in: hosting).isEmpty)
    }

    @Test func tabShowsTheDrawingInAPDFViewFittedToThePane() async throws {
        let chain = (0..<14).map { "N\($0)[Table \($0)]" }.joined(separator: " --> ")
        let source = "flowchart LR\n  \(chain)\n  %% \(UUID().uuidString.prefix(8))"
        let (window, hosting) = host(MermaidTabView(source: source, title: "Diagram"), size: NSSize(width: 500, height: 300))
        _ = window
        let rendering = try await drawn(source)
        try await waitUntil { !views(PDFView.self, in: hosting).isEmpty }
        let pdfView = try #require(views(PDFView.self, in: hosting).first)
        try await waitUntil { pdfView.scaleFactor < 1 }
        #expect(rendering.size.width > 500)
        #expect(pdfView.scaleFactor < 1)
        #expect(pdfView.scaleFactor >= CGFloat(MermaidTabView.minZoom))
        #expect(views(WKWebView.self, in: hosting).isEmpty)
    }

    /// `PDFView` puts the page on white paper, so the tab draws the light
    /// theme in dark mode too.
    @Test func tabDrawsTheLightThemeInDarkMode() async throws {
        let source = "flowchart LR\n  A --> B\n  %% \(UUID().uuidString.prefix(8))"
        let hosting = NSHostingView(rootView: MermaidTabView(source: source, title: "Diagram").environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        _ = try await drawn(source)
        #expect(MermaidRenderer.shared.cachedResult(source: source, isDark: true) == nil)
    }

    @Test func tabKeepsASmallDiagramAtFullSize() async throws {
        let source = "flowchart LR\n  A --> B\n  %% \(UUID().uuidString.prefix(8))"
        let (window, hosting) = host(MermaidTabView(source: source, title: "Diagram"), size: NSSize(width: 500, height: 300))
        _ = window
        _ = try await drawn(source)
        try await waitUntil { !views(PDFView.self, in: hosting).isEmpty }
        let pdfView = try #require(views(PDFView.self, in: hosting).first)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(pdfView.scaleFactor == 1)
    }

    /// The tab has no other place that says a file was saved.
    @Test func theExportButtonConfirmsASave() async throws {
        let source = "flowchart LR\n  A --> B\n  %% \(UUID().uuidString.prefix(8))"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Mermaid-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let suite = "Mermaid-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var answer: CheckedContinuation<URL?, Never>?
        let exporter = DiagramExporter(defaults: defaults) { _, _ in await withCheckedContinuation { answer = $0 } }
        // The checkmark stays until the test lets it go, so no slow machine
        // can miss it.
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        let said = Said()
        let tab = MermaidTabView(
            source: source, title: "Diagram", exporter: exporter, pause: { for await _ in released { break } }, announce: { said.texts.append($0) }
        )
        let (window, hosting) = host(tab, size: NSSize(width: 500, height: 300))
        _ = window
        _ = try await drawn(source)
        func bar() -> Data? {
            hosting.layoutSubtreeIfNeeded()
            let area = NSRect(x: 0, y: hosting.isFlipped ? 0 : hosting.bounds.maxY - 30, width: hosting.bounds.width, height: 30)
            guard let image = hosting.bitmapImageRepForCachingDisplay(in: area) else { return nil }
            hosting.cacheDisplay(in: area, to: image)
            return image.tiffRepresentation
        }
        func buttons() -> [DiagramDragView] { views(DiagramDragView.self, in: hosting) }
        try await waitUntil { !buttons().isEmpty }
        let before = try #require(bar())
        buttons().first?.onClick()
        // No second dialog, and nothing to drag, while the first is open.
        try await waitUntil { answer != nil && buttons().isEmpty }
        #expect(buttons().isEmpty)
        answer?.resume(returning: file)
        try await waitUntil { !buttons().isEmpty }
        #expect(FileManager.default.fileExists(atPath: file.path))
        // `waitUntil` ends without a failure when its time is up, so what it
        // saw is kept.
        var (isConfirmed, isBack) = (false, false)
        try await waitUntil {
            isConfirmed = bar() != before
            return isConfirmed
        }
        #expect(isConfirmed)
        #expect(said.texts == [DiagramText.saved(file.lastPathComponent)])
        release.yield()
        try await waitUntil {
            isBack = bar() == before
            return isBack
        }
        #expect(isBack)
    }

    @MainActor
    private final class Said {
        var texts: [String] = []
    }

    /// A `click … href` or a label link becomes a link in the PDF; its URL
    /// comes from the diagram source, so the tab's document drops it.
    @Test func linksInTheDrawingAreNotKept() async throws {
        let source = """
        flowchart LR
          A[Docs] --> B
          click A href "https://example.com/docs" _blank
        """
        let rendering = try await MermaidRenderer.shared.render(source: source, isDark: false)
        let document = try #require(MermaidPDFView.document(rendering.pdf))
        let page = try #require(document.page(at: 0))
        #expect(page.annotations.allSatisfy { $0.type != "Link" })
    }

    /// The file has what the tab shows, and none of the links.
    @Test func aDrawingIsSavedAndCopiedAsAPicture() async throws {
        let source = """
        flowchart LR
          A[Kho hàng] --> B[订单 & more]
          click A href "https://example.com/docs" _blank
        """
        let rendering = try await MermaidRenderer.shared.render(source: source, isDark: false)
        let content = DiagramFileContent(picture: rendering.picture)
        #expect(content.formats == [.png, .pdf])

        let png = try #require(NSBitmapImageRep(data: content.data(as: .png, scale: 3)))
        #expect(png.pixelsWide == Int((rendering.size.width * 3).rounded(.up)))
        #expect(png.colorAt(x: 1, y: 1)?.brightnessComponent == 1)
        let colors = Set((0..<png.pixelsWide).compactMap { png.colorAt(x: $0, y: png.pixelsHigh / 2)?.brightnessComponent })
        #expect(colors.count > 3)

        let document = try #require(PDFDocument(data: content.data(as: .pdf, scale: 1)))
        let page = try #require(document.page(at: 0))
        #expect(page.annotations.isEmpty)
        for name in ["Kho hàng", "订单 & more"] { #expect(!document.findString(name, withOptions: []).isEmpty, "\(name)") }

        try await ViewSnapshot.write("mermaid-tab", size: CGSize(width: 500, height: 300), MermaidTabView(source: source, title: "Diagram"))
        var printed: [NSPrintOperation] = []
        let printer = DiagramExporter(runPrint: { operation, _ in
            printed.append(operation)
            return true
        })
        await printer.print(rendering.picture, named: "Diagram 1", on: nil)
        #expect(printed.map(\.jobTitle) == ["Diagram 1"])
        #expect(printed.first?.printInfo.orientation == .landscape)

        let pasteboard = NSPasteboard.withUniqueName()
        DiagramExporter.put(rendering.picture.copy(), on: pasteboard)
        #expect(pasteboard.types?.contains(.png) == true && pasteboard.types?.contains(.pdf) == true)
        pasteboard.releaseGlobally()
    }
}
