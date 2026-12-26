import Foundation
import Testing
import WebKit
@testable import BerryUI

/// Records every message a page posts to the `probe` handler.
@MainActor
final class ProbeMessages: NSObject, WKScriptMessageHandler {
    private(set) var messages: [String] = []

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        messages.append(String(describing: message.body))
    }

    /// Adds this recorder as the `probe` handler of each new web view.
    func install(_ configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(self, name: "probe")
    }
}

/// Waits until `condition` holds or `seconds` of wall-clock time pass, so a
/// loaded runner does not turn a slow callback into a failure.
@MainActor
func waitUntil(seconds: Int = 30, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(nanoseconds: 50_000_000)
    }
}

@MainActor
@Suite("Sandboxed web renderer", .serialized)
struct SandboxedWebRendererTests {
    /// A page written to a temporary directory and served by a renderer.
    /// Its `<html>` has no `<head>`, so the handler adds no `<meta>` policy
    /// and only the response header can block the inline script: that is
    /// what shows WebKit applies a header policy to a custom scheme.
    final class Page {
        let directory: URL
        var files: [String: URL?] = [:]

        init(_ contents: [String: String]) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("sandboxed-renderer-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (path, text) in contents {
                let url = directory.appendingPathComponent(path)
                try Data(text.utf8).write(to: url)
                files[path] = url
            }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    private static let policy = "default-src 'none'; script-src \(SandboxedWebRenderer.scheme):; "
        + "style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'"

    private static let probePage = [
        "index.html": """
        <!DOCTYPE html><html><body>
        <script>window.webkit.messageHandlers.probe.postMessage('inline')</script>
        <script src="probe.js"></script>
        <script src="undeclared.js"></script>
        </body></html>
        """,
        "probe.js": "window.webkit.messageHandlers.probe.postMessage('served'); window.loadedAt = Date.now();",
    ]

    private func renderer(
        _ page: Page, probe: ProbeMessages? = nil, timeout: Duration = .seconds(10)
    ) -> SandboxedWebRenderer {
        SandboxedWebRenderer(
            name: "test", files: page.files, contentSecurityPolicy: Self.policy, timeout: timeout,
            configure: { configuration in probe?.install(configuration) }
        )
    }

    private func evaluate(_ script: String, in renderer: SandboxedWebRenderer) async throws -> String? {
        try await renderer.run { page in
            try await page.callAsyncJavaScript(script) as? String
        }
    }

    // MARK: - Scheme handler

    @Test func schemeHandlerServesOnlyDeclaredPaths() throws {
        let page = try Page(Self.probePage)
        let handler = WebRendererSchemeHandler(
            host: "test", files: page.files, verify: { _ in nil }, contentSecurityPolicy: Self.policy
        )
        let served = try #require(handler.response(for: URL(string: "berrydb-renderer://test/probe.js")!))
        #expect(served.mimeType == "text/javascript")
        #expect(String(data: served.data, encoding: .utf8)?.contains("served") == true)
        for refused in [
            "berrydb-renderer://test/undeclared.js",
            "berrydb-renderer://other/probe.js",
            "berrydb-renderer://test/../probe.js/..",
            "berrydb-renderer://test/sub/probe.js",
            "berrydb-renderer://test/probe.js?x=1",
            "https://test/probe.js",
        ] {
            #expect(handler.response(for: URL(string: refused)!) == nil, "\(refused)")
        }
    }

    /// An HTML file with a `<head>` gets the policy as a `<meta>` element
    /// too, in case a WebKit release ignores the header for this scheme.
    @Test func htmlCarriesThePolicyInAMetaElementToo() throws {
        let page = try Page(["index.html": "<!DOCTYPE html><html><head><title>t</title></head><body></body></html>"])
        let handler = WebRendererSchemeHandler(
            host: "test", files: page.files, verify: { _ in nil }, contentSecurityPolicy: Self.policy
        )
        let served = try #require(handler.response(for: URL(string: "berrydb-renderer://test/index.html")!))
        let html = try #require(String(data: served.data, encoding: .utf8))
        #expect(html.contains("<head><meta http-equiv=\"Content-Security-Policy\" content=\"\(Self.policy)\"><title>"))
    }

    @Test func missingFileFailsEveryJob() async throws {
        let page = try Page(Self.probePage)
        page.files["render.js"] = .some(nil)
        let renderer = renderer(page)
        await #expect(throws: WebRendererError.missingAsset("render.js")) {
            try await self.evaluate("return 'ran'", in: renderer)
        }
        #expect(renderer.webViewsCreated == 0)
    }

    @Test func fileThatFailsVerificationFailsEveryJob() async throws {
        let page = try Page(Self.probePage)
        let renderer = SandboxedWebRenderer(
            name: "test", files: page.files, verify: { _ in "probe.js" }, contentSecurityPolicy: Self.policy
        )
        await #expect(throws: WebRendererError.missingAsset("probe.js")) {
            try await self.evaluate("return 'ran'", in: renderer)
        }
    }

    // MARK: - Content security policy

    /// Control for `cspBlocksInlineScript`: a script the renderer serves
    /// reaches the probe. Without it, a silent probe proves nothing.
    @Test func allowedScriptCanReachProbe() async throws {
        let page = try Page(Self.probePage)
        let probe = ProbeMessages()
        let renderer = renderer(page, probe: probe)
        #expect(try await evaluate("return typeof window.loadedAt", in: renderer) == "number")
        try await waitUntil { probe.messages.contains("served") }
        #expect(probe.messages.contains("served"))
    }

    @Test func cspBlocksInlineScript() async throws {
        let page = try Page(Self.probePage)
        let probe = ProbeMessages()
        let renderer = renderer(page, probe: probe)
        _ = try await evaluate("return 'loaded'", in: renderer)
        try await waitUntil { probe.messages.contains("served") }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(probe.messages == ["served"])
    }

    /// The policy the Mermaid renderer uses stops a remote image and an
    /// inline event handler by itself, whatever Mermaid's sanitizer lets
    /// through. Without the policy the same page reaches the server and the
    /// handler runs, so a quiet server and probe under the policy are the
    /// policy's doing, and an `onerror` handler does fire in a web view that
    /// is never in a window.
    @Test(arguments: [true, false])
    func policyBlocksRemoteImageAndInlineHandler(withPolicy: Bool) async throws {
        let server = try await LoopbackHTTPServer.start()
        defer { server.stop() }
        let page = try Page(["index.html": """
            <!DOCTYPE html><html><body>
            <img src="\(server.url("/remote-image"))">
            <img src="about:blank" onerror="window.webkit.messageHandlers.probe.postMessage('onerror')">
            </body></html>
            """])
        let probe = ProbeMessages()
        let renderer = SandboxedWebRenderer(
            name: "test", files: page.files,
            contentSecurityPolicy: withPolicy ? MermaidRenderer.contentSecurityPolicy : nil,
            configure: { configuration in probe.install(configuration) }
        )
        _ = try await evaluate("return 'loaded'", in: renderer)
        if withPolicy {
            try await Task.sleep(nanoseconds: 500_000_000)
            #expect(server.requests.isEmpty, "\(server.requests)")
            #expect(probe.messages.isEmpty, "\(probe.messages)")
        } else {
            try await waitUntil { !server.requests.isEmpty && probe.messages.contains("onerror") }
            #expect(!server.requests.isEmpty)
            #expect(probe.messages.contains("onerror"))
        }
    }

    // MARK: - Navigation and windows

    @Test func navigationAwayFromRendererIsCancelled() async throws {
        let page = try Page(Self.probePage.merging(["other.html": "<html><body>other</body></html>"]) { $1 })
        let renderer = renderer(page)
        let pageURL = renderer.pageURL
        _ = try await evaluate("window.marker = 'kept'; return ''", in: renderer)
        for target in ["berrydb-renderer://test/other.html", "https://example.com/", "about:blank", "file:///etc/hosts"] {
            _ = try await evaluate("location.href = \(String(reflecting: target)); return ''", in: renderer)
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(try await evaluate("return window.marker", in: renderer) == "kept", "\(target)")
            #expect(renderer.webView?.url == pageURL, "\(target)")
        }
        #expect(renderer.webViewsCreated == 1)

        let other = URL(string: "berrydb-renderer://test/other.html")
        #expect(SandboxedWebRenderer.allowsNavigation(to: pageURL, type: .other, isMainFrame: true, pageURL: pageURL))
        #expect(!SandboxedWebRenderer.allowsNavigation(to: pageURL, type: .other, isMainFrame: false, pageURL: pageURL))
        #expect(!SandboxedWebRenderer.allowsNavigation(to: pageURL, type: .linkActivated, isMainFrame: true, pageURL: pageURL))
        #expect(!SandboxedWebRenderer.allowsNavigation(to: pageURL, type: .reload, isMainFrame: true, pageURL: pageURL))
        #expect(!SandboxedWebRenderer.allowsNavigation(to: other, type: .other, isMainFrame: true, pageURL: pageURL))
        #expect(!SandboxedWebRenderer.allowsNavigation(to: nil, type: .other, isMainFrame: true, pageURL: pageURL))
    }

    @Test func windowOpenCreatesNoWebView() async throws {
        let page = try Page(Self.probePage)
        let renderer = renderer(page)
        #expect(try await evaluate(
            "return String(window.open('berrydb-renderer://test/index.html') === null)", in: renderer
        ) == "true")
        let webView = try #require(renderer.webView)
        let opened = renderer.webView(
            webView, createWebViewWith: WKWebViewConfiguration(), for: WKNavigationAction(),
            windowFeatures: WKWindowFeatures()
        )
        #expect(opened == nil)
        #expect(renderer.webViewsCreated == 1)
    }

    // MARK: - Time limit and process exit

    @Test func watchdogRecyclesWebViewAndQueueContinues() async throws {
        let page = try Page(Self.probePage)
        // Long enough for a web view to start on a busy computer, twice.
        let renderer = renderer(page, timeout: .seconds(10))
        _ = try await evaluate("return 'loaded'", in: renderer)
        weak var stuck: WKWebView?
        stuck = renderer.webView

        let looping = Task { try await evaluate("while (true) {} return 'never'", in: renderer) }
        let next = Task { try await evaluate("return 'next'", in: renderer) }
        await #expect(throws: WebRendererError.timedOut) { try await looping.value }
        #expect(try await next.value == "next")
        #expect(renderer.webViewsCreated == 2)
        // The stuck web view is released, which is what ends its content
        // process; one kept alive by the abandoned job would keep the loop
        // running.
        try await waitUntil { stuck == nil }
        #expect(stuck == nil)
    }

    @Test func contentProcessTerminationRerendersFromStoredSource() async throws {
        let page = try Page(Self.probePage)
        let renderer = renderer(page)
        _ = try await evaluate("return 'loaded'", in: renderer)
        let first = try #require(renderer.webView)

        let pending = Task { try await evaluate("await new Promise(() => {}); return 'never'", in: renderer) }
        try await waitUntil { renderer.isBusy }
        renderer.webViewWebContentProcessDidTerminate(first)
        await #expect(throws: WebRendererError.processTerminated) { try await pending.value }
        #expect(try await evaluate("return 'again'", in: renderer) == "again")
        #expect(renderer.webViewsCreated == 2)
        #expect(renderer.webView !== first)
    }
}
