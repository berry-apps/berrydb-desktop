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
///
/// Serialized because every case loads the 3.5 MB mermaid.min.js into its
/// own web view on the main actor. Run in parallel, the 64 cases kept the
/// main actor busy enough that each render test finished only after 5-6.5 s
/// on a 10-core machine, against 0.5-1.8 s one at a time; on a 3-core CI
/// runner shared with the rest of the test run, that wait is longer still.
@MainActor
@Suite("Mermaid rendering of untrusted diagram source", .serialized)
struct MermaidRenderingTests {
    /// URLs the view handed to `openURL`. Every harness installs a handler
    /// that records instead of opening, so no test launches a browser.
    @MainActor final class OpenedURLs {
        var urls: [String] = []
    }

    private struct Harness: View {
        let source: String
        var opened = OpenedURLs()
        var body: some View {
            MermaidBlock(source: source).frame(width: 500, height: 400)
                .environment(\.openURL, OpenURLAction { url in
                    opened.urls.append(url.absoluteString)
                    return .handled
                })
        }
    }

    private struct TabHarness: View {
        let source: String
        var opened = OpenedURLs()
        var body: some View {
            MermaidTabView(source: source)
                .environment(\.openURL, OpenURLAction { url in
                    opened.urls.append(url.absoluteString)
                    return .handled
                })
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

    /// Waits until the page has drawn a diagram or shown an error. The limit
    /// is wall-clock time, not a number of polls: on a loaded runner each
    /// JavaScript round trip waits for the main actor, so a fixed number of
    /// polls ends sooner in real time than its nominal budget.
    private func waitUntilDrawn(_ webView: WKWebView) async throws {
        let done = "!!document.querySelector('.mermaid svg') || !!document.querySelector('.err')"
        let deadline = ContinuousClock.now + .seconds(60)
        var finished = false
        while !finished, ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            finished = await evaluate(done, in: webView) == "true"
        }
        try #require(finished, "the page neither rendered a diagram nor reported an error")
    }

    /// Clicks the link with id `l` and waits until the view has handed a URL
    /// to `openURL` or the wall-clock limit passes, so a busy runner does not
    /// turn a slow navigation decision into a failure. The second after that
    /// leaves time for a page load the view should not have started to reach
    /// the server or change the view's URL.
    private func clickLink(in webView: WKWebView, opened: OpenedURLs) async throws {
        try #require(await evaluate("!!document.getElementById('l')", in: webView) == "true")
        _ = await evaluate("document.getElementById('l').click()", in: webView)
        let deadline = ContinuousClock.now + .seconds(60)
        while opened.urls.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 1_000_000_000)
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
        try await waitUntilDrawn(webView)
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
            TabHarness(source: "flowchart LR\n  \(chain)"), size: NSSize(width: 500, height: 300)
        )
        _ = hosting
        #expect(await evaluate("document.querySelectorAll('.mermaid svg .node').length", in: webView) == "14")
        #expect(await evaluate("document.querySelector('.mermaid svg').getBoundingClientRect().width > 0", in: webView) == "true")
        #expect(await evaluate("document.querySelector('.mermaid').style.transform.includes('scale(')", in: webView) == "true")
        #expect(await evaluate("!!document.querySelector('.err')", in: webView) == "false")
    }

    /// The tab draws the diagram at its native size and zooms out once so a
    /// large one fits the pane. The SVG Mermaid emits has `width="100%"`,
    /// which inside the tab's absolutely positioned container resolved to
    /// half the pane (observed with 10.9.3 and 11.17.2): a 14-node chain
    /// measured about 250 px in a 500 px pane, so the fit never zoomed out
    /// and the diagram stayed squeezed into half the pane.
    @Test(arguments: [("LR", true), ("TD", false)])
    func tabFitsALargeDiagramToThePane(direction: String, isWide: Bool) async throws {
        let chain = (0..<14).map { "N\($0)[Table \($0)]" }.joined(separator: " --> ")
        let (hosting, webView) = try await render(
            TabHarness(source: "flowchart \(direction)\n  \(chain)"), size: NSSize(width: 500, height: 300)
        )
        _ = hosting
        let svg = "document.querySelector('.mermaid svg')"
        #expect(await evaluate("zoomLevel < 1", in: webView) == "true")
        // Native size: the laid-out width before the zoom transform matches
        // the diagram's own viewBox.
        #expect(await evaluate(
            "Math.abs(\(svg).getBoundingClientRect().width / zoomLevel - \(svg).viewBox.baseVal.width) < 2", in: webView
        ) == "true")
        // After the zoom the diagram fills the pane along its long side
        // without overflowing it.
        let (extent, viewport) = isWide ? ("width", "innerWidth") : ("height", "innerHeight")
        #expect(await evaluate(
            "\(svg).getBoundingClientRect().\(extent) <= window.\(viewport)", in: webView
        ) == "true")
        #expect(await evaluate(
            "\(svg).getBoundingClientRect().\(extent) > window.\(viewport) * 0.75", in: webView
        ) == "true")
    }

    @Test func tabKeepsASmallDiagramAtFullSize() async throws {
        let (hosting, webView) = try await render(
            TabHarness(source: "flowchart LR\n  A --> B"), size: NSSize(width: 500, height: 300)
        )
        _ = hosting
        #expect(await evaluate("zoomLevel", in: webView) == "1")
        #expect(await evaluate(
            "Math.abs(document.querySelector('.mermaid svg').getBoundingClientRect().width - document.querySelector('.mermaid svg').viewBox.baseVal.width) < 2",
            in: webView
        ) == "true")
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
    /// The page's content security policy now refuses inline handlers on any
    /// Mermaid release, so the first half checks both defenses together. The
    /// second half watches the document for an element carrying an `on…`
    /// attribute at any moment: with 10.9.3 the unsanitized label is inserted
    /// while it is measured and this records it, with 11.17.2 nothing is, so
    /// the Mermaid fix itself stays under test.
    @Test func sequenceLabelWithMathCannotRunScript() async throws {
        let source = #"""
        sequenceDiagram
          participant A as Alice<img src="about:blank" onerror="document.documentElement.dataset.injected=1">$$\text{Alice}$$
          A->>John: Hello John
        """#
        let (hosting, webView) = try await render(source)
        _ = hosting
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(await evaluate("document.documentElement.dataset.injected === undefined", in: webView) == "true")

        let (window, page) = try await renderPage(source, zoomable: false)
        _ = window
        #expect(await evaluate("JSON.stringify(window.inlineHandlers)", in: page) == "[]")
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

    // MARK: - Content security policy

    /// Strict mode keeps an `<img>` with a remote `src` and a `style`
    /// attribute with a remote `url()` in a label (observed with 10.9.3 and
    /// 11.17.2). Without a content security policy both load as soon as the
    /// diagram renders, so a diagram could carry data it was given out in
    /// the URL. The `@import` is stripped by Mermaid's sanitizer today and is
    /// kept here in case that changes.
    @Test func diagramCannotLoadRemoteResources() async throws {
        let server = try await LoopbackHTTPServer.start()
        defer { server.stop() }
        let (hosting, webView) = try await render("""
        flowchart LR
          A["<img src='\(server.url("/label-image"))'>"] --> B[Plain]
          C["<span style='background-image:url(\(server.url("/span-bg")))'>x</span>"]
          D["<style>@import url(\(server.url("/import")));</style>y"]
        """)
        _ = hosting
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(server.requests.isEmpty, "the page reached the network: \(server.requests)")
    }

    /// Same check on the page itself, with violations recorded: the image
    /// is still in the diagram and the policy is what stops it.
    @Test func remoteImageIsBlockedByThePolicy() async throws {
        let server = try await LoopbackHTTPServer.start()
        defer { server.stop() }
        let (window, webView) = try await renderPage("""
        flowchart LR
          A["<img src='\(server.url("/label-image"))'>"] --> B[Plain]
        """, zoomable: false)
        _ = window
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(await evaluate("document.querySelectorAll('.mermaid img').length", in: webView) == "1")
        #expect(await evaluate("window.cspViolations.some(v => v.startsWith('img-src'))", in: webView) == "true")
        #expect(server.requests.isEmpty, "the page reached the network: \(server.requests)")
    }

    @Test func everyScriptOnThePageCarriesTheNonce() throws {
        let nonce = MermaidWebView.makeNonce()
        let html = MermaidWebView.html(source: "flowchart LR\n A --> B", isDark: false, zoomable: true, zoom: 1, nonce: nonce)
        let policy = try #require(html.range(of: "<meta http-equiv=\"Content-Security-Policy\""))
        let firstScript = try #require(html.range(of: "<script"))
        #expect(policy.lowerBound < firstScript.lowerBound)
        #expect(html.contains("script-src 'nonce-\(nonce)'"))
        let scripts = html.components(separatedBy: "<script").count - 1
        #expect(scripts == 2)
        #expect(html.components(separatedBy: "<script nonce=\"\(nonce)\">").count - 1 == scripts)
    }

    @Test func eachRenderGetsAFreshNonce() {
        let nonces = Set((0..<32).map { _ in MermaidWebView.makeNonce() })
        #expect(nonces.count == 32)
        // 16 random bytes in base64.
        #expect(nonces.allSatisfy { $0.count == 24 && Data(base64Encoded: $0)?.count == 16 })
    }

    /// One source for each of 22 diagram types, the established ones and the
    /// newer grammar-based ones (packet, architecture, radar, treemap), plus
    /// a KaTeX label: each must still render once the page refuses inline
    /// event handlers, scripts without the nonce, `eval` and every remote
    /// load, and must not trip the policy on the way.
    nonisolated static let diagramTypes: [String] = [
        "flowchart TD\n  A[Orders] --> B{Paid?}\n  B -->|yes| C[Ship]",
        "flowchart LR\n  A[\"$$x^2 + y^2$$\"] --> B",
        "sequenceDiagram\n  App->>DB: SELECT 1\n  DB-->>App: 1 row",
        "classDiagram\n  class Order {\n    +int id\n    +ship()\n  }\n  Customer \"1\" --> \"*\" Order",
        "stateDiagram-v2\n  [*] --> Idle\n  Idle --> Running : start\n  Running --> [*]",
        "erDiagram\n  USER ||--o{ ORDER : places\n  USER {\n    int id\n    string email\n  }",
        "gantt\n  dateFormat YYYY-MM-DD\n  section Schema\n  Add column :a1, 2026-01-01, 3d\n  Backfill :after a1, 2d",
        "pie title Rows\n  \"orders\" : 40\n  \"users\" : 25",
        "mindmap\n  root((Database))\n    Tables\n      orders\n    Views",
        "gitGraph\n  commit\n  branch feature\n  commit\n  checkout main\n  merge feature",
        "journey\n  title Checkout\n  section Cart\n    Add item: 5: Shopper",
        "timeline\n  title Releases\n  2025 : First\n  2026 : Second",
        "quadrantChart\n  x-axis Low reads --> High reads\n  y-axis Low writes --> High writes\n  orders: [0.8, 0.3]",
        "xychart-beta\n  x-axis [jan, feb]\n  y-axis \"Rows\" 0 --> 100\n  bar [40, 70]",
        "sankey-beta\n\norders,users,10\norders,items,5",
        "block-beta\n  columns 2\n  a b",
        "packet-beta\n  0-15: \"Source Port\"\n  16-31: \"Destination Port\"",
        "architecture-beta\n  group api(cloud)[API]\n  service db(database)[Database] in api\n  service web(server)[Server] in api\n  db:L -- R:web",
        "radar-beta\n  axis a[\"A\"], b[\"B\"], c[\"C\"]\n  curve x[\"X\"]{1, 2, 3}",
        "treemap-beta\n\"Tables\"\n    \"orders\": 40\n    \"users\": 25",
        "kanban\n  todo[Todo]\n    t1[Add index]\n  done[Done]\n    t2[Backfill]",
        "requirementDiagram\n  requirement r1 {\n    id: 1\n    text: rows are kept\n    risk: low\n    verifymethod: test\n  }\n  element e1 {\n    type: table\n  }\n  e1 - satisfies -> r1",
        "C4Context\n  Person(user, \"User\")\n  System(app, \"App\")\n  Rel(user, app, \"Uses\")",
    ]

    @Test(arguments: diagramTypes, [false, true])
    func diagramTypeRendersUnderThePolicy(source: String, zoomable: Bool) async throws {
        let (window, webView) = try await renderPage(source, zoomable: zoomable)
        _ = window
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(await evaluate("document.querySelector('.err') && document.querySelector('.err').textContent", in: webView) == "null")
        #expect(await evaluate("document.querySelectorAll('.error-icon').length", in: webView) == "0")
        #expect(await evaluate("JSON.stringify(window.cspViolations)", in: webView) == "[]")
    }

    // MARK: - Navigation

    @Test func onlyThePageItselfLoadsInTheView() throws {
        let blank = try #require(URL(string: "about:blank"))
        let link = try #require(URL(string: "https://example.com/docs"))
        #expect(MermaidWebView.navigationDecision(type: .other, url: blank, isMainFrame: true) == .allow)
        #expect(MermaidWebView.navigationDecision(type: .other, url: blank, isMainFrame: false) == .cancel)
        #expect(MermaidWebView.navigationDecision(type: .other, url: link, isMainFrame: true) == .cancel)
        #expect(MermaidWebView.navigationDecision(type: .reload, url: blank, isMainFrame: true) == .cancel)
        #expect(MermaidWebView.navigationDecision(type: .linkActivated, url: blank, isMainFrame: true) == .cancel)
        #expect(MermaidWebView.navigationDecision(type: .formSubmitted, url: link, isMainFrame: true) == .cancel)
        #expect(MermaidWebView.navigationDecision(type: .other, url: nil, isMainFrame: true) == .cancel)
    }

    @Test func onlyAClickedWebLinkOpensExternally() throws {
        let web = try #require(URL(string: "HTTPS://example.com/docs"))
        #expect(MermaidWebView.navigationDecision(type: .linkActivated, url: web, isMainFrame: true) == .openExternally(web))
        #expect(MermaidWebView.navigationDecision(type: .linkActivated, url: web, isMainFrame: false) == .openExternally(web))
        for other in ["file:///etc/hosts", "mailto:a@example.com", "javascript:void(0)", "data:text/html,x", "ssh://example.com"] {
            let url = try #require(URL(string: other))
            #expect(MermaidWebView.navigationDecision(type: .linkActivated, url: url, isMainFrame: true) == .cancel, "\(other)")
        }
    }

    /// Strict mode keeps a working `<a href>` in a label (observed with
    /// 10.9.3 and 11.17.2). A click must not replace the diagram with a
    /// remote page inside the app's window, where that page could post to
    /// the view's message handlers; an http or https link opens through
    /// `openURL` instead, like a link in the chat transcript.
    @Test(arguments: ["", " target='_blank'"])
    func linkInADiagramOpensOutsideTheView(target: String) async throws {
        let server = try await LoopbackHTTPServer.start()
        defer { server.stop() }
        let harness = Harness(source: """
        flowchart LR
          A["<a id='l'\(target) href='\(server.url("/link"))'>Open docs</a>"] --> B
        """)
        let (hosting, webView) = try await render(harness, size: NSSize(width: 600, height: 500))
        _ = hosting
        try await clickLink(in: webView, opened: harness.opened)
        #expect(webView.url?.absoluteString == "about:blank")
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(server.requests.isEmpty, "the view loaded the link: \(server.requests)")
        #expect(harness.opened.urls == [server.url("/link")])
    }

    @Test func linkInTheTabOpensOutsideTheView() async throws {
        let server = try await LoopbackHTTPServer.start()
        defer { server.stop() }
        let harness = TabHarness(source: """
        flowchart LR
          A["<a id='l' href='\(server.url("/link"))'>Open docs</a>"] --> B
        """)
        let (hosting, webView) = try await render(harness, size: NSSize(width: 600, height: 500))
        _ = hosting
        try await clickLink(in: webView, opened: harness.opened)
        #expect(webView.url?.absoluteString == "about:blank")
        #expect(await evaluate("!!document.querySelector('.mermaid svg')", in: webView) == "true")
        #expect(server.requests.isEmpty, "the view loaded the link: \(server.requests)")
        #expect(harness.opened.urls == [server.url("/link")])
    }

    // MARK: - Page harness

    private final class IgnoredMessages: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {}
    }

    /// Loads the page `MermaidWebView` builds into a web view that also runs
    /// a script before the page's own and records every content security
    /// policy violation in `window.cspViolations`, as
    /// "<directive> <blocked URI>". The window is returned so the caller
    /// keeps it alive.
    private func renderPage(_ source: String, zoomable: Bool) async throws -> (NSWindow, WKWebView) {
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: """
            window.cspViolations = [];
            document.addEventListener('securitypolicyviolation', (e) => {
              window.cspViolations.push(e.violatedDirective + ' ' + e.blockedURI);
            });
            window.inlineHandlers = [];
            const recordHandlers = (node) => {
              if (node.nodeType !== Node.ELEMENT_NODE) return;
              for (const el of [node, ...node.querySelectorAll('*')]) {
                for (const attr of el.attributes) {
                  if (attr.name.toLowerCase().startsWith('on')) {
                    window.inlineHandlers.push(el.tagName + ' ' + attr.name);
                  }
                }
              }
            };
            new MutationObserver((records) => {
              for (const record of records) {
                if (record.type === 'attributes') recordHandlers(record.target);
                record.addedNodes.forEach(recordHandlers);
              }
            }).observe(document, { subtree: true, childList: true, attributes: true });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(IgnoredMessages(), name: "sizeChanged")
        config.userContentController.add(IgnoredMessages(), name: "zoomChanged")
        let size = NSSize(width: 600, height: 500)
        let webView = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: config)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.contentView = webView
        let html = MermaidWebView.html(
            source: source, isDark: false, zoomable: zoomable, zoom: 1, nonce: MermaidWebView.makeNonce()
        )
        webView.loadHTMLString(html, baseURL: nil)
        try await waitUntilDrawn(webView)
        try await Task.sleep(nanoseconds: 300_000_000)
        return (window, webView)
    }
}
