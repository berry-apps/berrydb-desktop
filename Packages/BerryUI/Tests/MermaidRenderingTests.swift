import AppKit
import SwiftUI
import Testing
import WebKit
@testable import BerryUI

/// Renders diagrams through the real `MermaidBlock` and the bundled
/// mermaid.min.js, then inspects the page. Diagram source reaches this view
/// from model output, so the page is treated as rendering untrusted input:
/// the injection cases below are the proofs of concept published with the
/// upstream advisories that the vendored release must fix.
@MainActor
@Suite("Mermaid rendering of untrusted diagram source")
struct MermaidRenderingTests {
    private struct Harness: View {
        let source: String
        var body: some View {
            MermaidBlock(source: source).frame(width: 500, height: 400)
        }
    }

    private func findWebView(_ view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for sub in view.subviews {
            if let found = findWebView(sub) { return found }
        }
        return nil
    }

    /// Evaluates `expression` and returns its value converted to a string in
    /// the page, so the result crossing back is always a `String`.
    private func evaluate(_ expression: String, in webView: WKWebView) async -> String? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("String(\(expression))") { value, _ in
                continuation.resume(returning: value as? String)
            }
        }
    }

    /// Renders `source` in the inline chat block.
    private func render(_ source: String) async throws -> (NSHostingView<Harness>, WKWebView) {
        try await render(Harness(source: source), size: NSSize(width: 600, height: 500))
    }

    /// Loads `view` into an off-screen window and waits until its page has
    /// either drawn a diagram or shown an error, then a little longer so
    /// event handlers an injected element registered (an `<img onerror>`
    /// fires after its load fails) have run before the caller inspects the
    /// page. The hosting view is returned so the caller keeps it alive.
    private func render<V: View>(_ view: V, size: NSSize) async throws -> (NSHostingView<V>, WKWebView) {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        // Not ordered on screen, for the reason MermaidViewTests gives.
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()

        let webView = try #require(findWebView(hosting))
        let done = "!!document.querySelector('.mermaid svg') || !!document.querySelector('.err')"
        var finished = false
        for _ in 0..<200 where !finished {
            try await Task.sleep(nanoseconds: 50_000_000)
            finished = await evaluate(done, in: webView) == "true"
        }
        try #require(finished, "the page neither rendered a diagram nor reported an error")
        try await Task.sleep(nanoseconds: 500_000_000)
        return (hosting, webView)
    }

    @Test func flowchartRendersAnSVG() async throws {
        let (hosting, webView) = try await render("""
        flowchart LR
          A[Orders] --> B{Paid?}
          B -->|yes| C[Ship]
          B -->|no| D[Remind]
        """)
        _ = hosting
        #expect(await evaluate("document.querySelectorAll('.mermaid svg .node').length", in: webView) == "4")
        #expect(await evaluate("!!document.querySelector('.err')", in: webView) == "false")
    }

    /// The tab view runs its own page script: pan and zoom handlers, the
    /// initial fit, and `mermaidSetZoom`, which applies the zoom as a
    /// transform once the diagram is drawn.
    @Test func tabViewRendersAndAppliesItsZoom() async throws {
        let chain = (0..<14).map { "N\($0)[Table \($0)]" }.joined(separator: " --> ")
        let (hosting, webView) = try await render(
            MermaidTabView(source: "flowchart LR\n  \(chain)"), size: NSSize(width: 500, height: 300)
        )
        _ = hosting
        #expect(await evaluate("document.querySelectorAll('.mermaid svg .node').length", in: webView) == "14")
        #expect(await evaluate("document.querySelector('.mermaid svg').getBoundingClientRect().width > 0", in: webView) == "true")
        #expect(await evaluate("document.querySelector('.mermaid').style.transform.includes('scale(')", in: webView) == "true")
        #expect(await evaluate("!!document.querySelector('.err')", in: webView) == "false")
    }

    @Test func sequenceDiagramRendersAnSVG() async throws {
        let (hosting, webView) = try await render("""
        sequenceDiagram
          participant App
          participant DB
          App->>DB: SELECT 1
          DB-->>App: 1 row
        """)
        _ = hosting
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(await evaluate("!!document.querySelector('.err')", in: webView) == "false")
    }

    /// GHSA-7rqq-prvp-x9jh: a sequence diagram label holding a KaTeX
    /// expression reached `innerHTML` unsanitized while its size was measured,
    /// so markup in the label ran script. Fixed in 10.9.4 and 11.10.0.
    /// `about:blank` makes the image fail without any network request; the
    /// advisory's `src="x"` never fires `error` in a page loaded with a nil
    /// base URL (observed in WKWebView), which would hide the injection.
    @Test func sequenceLabelWithMathCannotRunScript() async throws {
        let (hosting, webView) = try await render(#"""
        sequenceDiagram
          participant A as Alice<img src="about:blank" onerror="document.documentElement.dataset.injected=1">$$\text{Alice}$$
          A->>John: Hello John
        """#)
        _ = hosting
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(await evaluate("document.documentElement.dataset.injected === undefined", in: webView) == "true")
    }

    /// GHSA-ghcm-xqfw-q4vr: a state diagram `classDef` could close the
    /// diagram's `<style>` and `<svg>` and place arbitrary elements in the
    /// page. Fixed in 10.9.6 and 11.15.0.
    @Test func stateClassDefCannotEscapeTheDiagram() async throws {
        let (hosting, webView) = try await render("""
        stateDiagram-v2
          classDef xss fill:red</style></svg><div id="escaped-marker">escaped</div><svg><style>a:b
          [*] --> A:::xss
        """)
        _ = hosting
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(await evaluate("document.getElementById('escaped-marker') === null", in: webView) == "true")
    }

    /// A Mermaid parse error quotes up to 20 characters of source on each
    /// side of the failure point in its message (observed with 10.9.3 and
    /// 11.17.2), and the page shows that message, so it must land as text:
    /// as markup, a short tag in the source would become an element of the
    /// page whatever `securityLevel` says.
    @Test func parseErrorMessageIsShownAsText() async throws {
        let (hosting, webView) = try await render("""
        flowchart LR
          A --> <img src="about:blank">
        """)
        _ = hosting
        #expect(await evaluate("document.querySelector('.err').textContent.includes('<img')", in: webView) == "true")
        #expect(await evaluate("document.querySelectorAll('img').length", in: webView) == "0")
    }
}
