import Foundation
import WebKit

/// Why a `SandboxedWebRenderer` job did not finish.
enum WebRendererError: Error, Equatable, Sendable {
    /// A file the renderer declares is not in the app, or is not the file
    /// its provenance record names.
    case missingAsset(String)
    /// The job ran past the renderer's time limit; the web view was replaced.
    case timedOut
    /// The web content process exited while the job ran.
    case processTerminated
    /// The renderer page failed to load.
    case loadFailed(String)
}

/// Runs a page from files inside the app in one hidden, long-lived WKWebView
/// that is never attached to a window, so code that needs a browser engine
/// (Mermaid today) can run on untrusted input without reaching anything else.
///
/// What confines the page:
/// - Files are served only through `WebRendererSchemeHandler` under
///   `berrydb-renderer://<name>/`, and only the paths the renderer declares;
///   any other path gets a 404. Nothing is loaded from disk by URL.
/// - The content security policy travels in the response header, and in a
///   `<meta>` element added to every HTML file in case WebKit ignores the
///   header for a custom scheme.
/// - The navigation policy lets the main frame load the renderer's
///   `index.html` and nothing else, so a link or script in rendered content
///   cannot replace the page.
/// - `window.open` never creates a web view, website data is never written
///   to disk, and the web view is never on screen.
/// - Jobs run one at a time. Each must finish within `timeout`; past it, the
///   web view is dropped and a new one serves the next job, so a hostile
///   input delays later jobs by at most that limit.
/// - Input reaches the page only as `callAsyncJavaScript` arguments, never
///   by building script text.
@MainActor
final class SandboxedWebRenderer: NSObject {
    static let scheme = "berrydb-renderer"

    let name: String
    /// Changed only by tests that draw through a renderer they did not make.
    var timeout: Duration
    private let schemeHandler: WebRendererSchemeHandler
    private let configure: (WKWebViewConfiguration) -> Void
    private var tail: Task<Void, Never>?
    private var interrupt: ((WebRendererError) -> Void)?
    private var pageLoad: CheckedContinuation<Void, Error>?

    /// The web view serving jobs, nil until the first job and after one was
    /// dropped.
    private(set) var webView: WKWebView?
    /// How many web views this renderer has created.
    private(set) var webViewsCreated = 0

    /// - Parameters:
    ///   - name: The host part of the renderer's URLs.
    ///   - files: Every path the page may load, relative to the renderer's
    ///     root, with the file that serves it. A nil URL marks a file the app
    ///     does not contain, and every job then fails with `missingAsset`.
    ///     `index.html` is the page itself.
    ///   - verify: Checks the files' contents before the first page load,
    ///     returning the path of a file that does not match its record.
    ///   - contentSecurityPolicy: The policy for every response. Nil only in
    ///     tests that check what the page does without one.
    ///   - configure: Applied to each new web view's configuration; tests add
    ///     message handlers here.
    init(
        name: String,
        files: [String: URL?],
        verify: @escaping @Sendable ([String: Data]) -> String? = { _ in nil },
        contentSecurityPolicy: String?,
        timeout: Duration = .seconds(10),
        configure: @escaping (WKWebViewConfiguration) -> Void = { _ in }
    ) {
        self.name = name
        self.timeout = timeout
        self.configure = configure
        schemeHandler = WebRendererSchemeHandler(
            host: name, files: files, verify: verify, contentSecurityPolicy: contentSecurityPolicy
        )
    }

    var pageURL: URL { URL(string: "\(Self.scheme)://\(name)/index.html")! }

    /// True while a job runs.
    var isBusy: Bool { interrupt != nil }

    /// Runs `job` against the loaded page once every job queued before it has
    /// finished. The job's own work counts toward the time limit; loading the
    /// page for a new web view counts too.
    func run<T: Sendable>(_ job: @escaping @MainActor (RendererPage) async throws -> T) async throws -> T {
        let previous = tail
        let task = Task { @MainActor () async throws -> T in
            await previous?.value
            return try await self.perform(job)
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }

    private func perform<T: Sendable>(_ job: @escaping @MainActor (RendererPage) async throws -> T) async throws -> T {
        if let missing = schemeHandler.missingAsset { throw WebRendererError.missingAsset(missing) }
        return try await withTimeLimit {
            try await job(RendererPage(webView: try await self.loadedWebView()))
        }
    }

    private func loadedWebView() async throws -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: Self.scheme)
        configure(configuration)
        // Large enough that a diagram lays out at its natural width; the
        // view is never on screen, so the size costs no drawing.
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1600, height: 1200), configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        self.webView = webView
        webViewsCreated += 1
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pageLoad = continuation
            webView.load(URLRequest(url: pageURL))
        }
        return webView
    }

    /// Runs `body`, failing with `timedOut` once `timeout` passes or with
    /// `processTerminated` when the content process exits, whichever comes
    /// first. On a timeout the web view is dropped: a page stuck in a loop
    /// never returns control, and only a new web view can serve the next job.
    private func withTimeLimit<T: Sendable>(_ body: @escaping @MainActor () async throws -> T) async throws -> T {
        let outcome = Outcome<T>()
        return try await withCheckedThrowingContinuation { continuation in
            outcome.continuation = continuation
            let work = Task { @MainActor in
                do { outcome.finish(.success(try await body())) } catch { outcome.finish(.failure(error)) }
            }
            let nanoseconds = UInt64(timeout.components.seconds) * 1_000_000_000
                + UInt64(timeout.components.attoseconds / 1_000_000_000)
            // Task.sleep(nanoseconds:) rather than a Clock-based sleep: the
            // generic one crashed release builds in another view of this
            // module (swiftlang/swift#86204).
            let timer = Task { @MainActor in
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled, outcome.finish(.failure(WebRendererError.timedOut)) else { return }
                work.cancel()
                self.dropWebView()
            }
            interrupt = { error in outcome.finish(.failure(error)) }
            outcome.onFinish = { [weak self] in
                timer.cancel()
                self?.interrupt = nil
            }
        }
    }

    private func dropWebView() {
        guard let webView else { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        self.webView = nil
        if let pageLoad {
            self.pageLoad = nil
            pageLoad.resume(throwing: WebRendererError.processTerminated)
        }
    }
}

/// The page a job works on. It holds the web view weakly and calls WebKit's
/// completion-handler methods, so a job stuck waiting on the page keeps no
/// reference to the web view: once the renderer drops it, the web view is
/// released, WebKit closes the page and ends its content process, and the
/// pending call completes with an error. An `async` WebKit method would
/// retain the web view until the page answered, which a page in an endless
/// loop never does.
@MainActor
final class RendererPage {
    private weak var webView: WKWebView?

    init(webView: WKWebView) {
        self.webView = webView
    }

    /// `callAsyncJavaScript` in the page's own content world, with input
    /// passed only as `arguments`.
    func callAsyncJavaScript(_ body: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PageValue, Error>) in
            // The web view is looked up inside this synchronous closure, so
            // no strong reference outlives the call while the job waits.
            guard let webView else {
                continuation.resume(throwing: WebRendererError.processTerminated)
                return
            }
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                switch result {
                case .success(let value): continuation.resume(returning: PageValue(value: value))
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }.value
    }

    /// What the page returned. Values from WebKit are property-list types
    /// (strings, numbers, arrays, dictionaries) that cross from WebKit's
    /// callback to the awaiting job on the main actor and are never mutated,
    /// which is why the box is declared `@unchecked Sendable`.
    private struct PageValue: @unchecked Sendable {
        let value: Any?
    }

    /// A PDF of `rect` in page coordinates. The web view grows to hold the
    /// rect first, so content past the view's initial size is not cut off.
    func pdf(of rect: CGRect) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            guard let webView else {
                continuation.resume(throwing: WebRendererError.processTerminated)
                return
            }
            let frame = webView.frame.size
            if frame.width < rect.maxX || frame.height < rect.maxY {
                webView.setFrameSize(NSSize(width: max(frame.width, rect.maxX), height: max(frame.height, rect.maxY)))
            }
            let configuration = WKPDFConfiguration()
            configuration.rect = rect
            webView.createPDF(configuration: configuration) { result in
                continuation.resume(with: result)
            }
        }
    }
}

/// Resumes a continuation exactly once, whichever of the job, the timer or
/// a process exit gets there first.
@MainActor
private final class Outcome<T: Sendable> {
    var continuation: CheckedContinuation<T, Error>?
    var onFinish: (() -> Void)?

    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        onFinish?()
        onFinish = nil
        continuation.resume(with: result)
        return true
    }
}

extension SandboxedWebRenderer: WKNavigationDelegate, WKUIDelegate {
    /// The main frame may load the renderer's page and nothing else. A link
    /// in rendered content, a form, a reload or a script assigning
    /// `location` is cancelled; nothing is opened outside the view either,
    /// since every such URL comes from the content being rendered.
    static func allowsNavigation(to url: URL?, type: WKNavigationType, isMainFrame: Bool, pageURL: URL) -> Bool {
        isMainFrame && type == .other && url == pageURL
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = Self.allowsNavigation(
            to: navigationAction.request.url, type: navigationAction.navigationType,
            isMainFrame: navigationAction.targetFrame?.isMainFrame ?? false, pageURL: pageURL
        )
        decisionHandler(allowed ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, let pageLoad else { return }
        self.pageLoad = nil
        pageLoad.resume()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failPageLoad(webView, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failPageLoad(webView, error)
    }

    private func failPageLoad(_ webView: WKWebView, _ error: Error) {
        guard webView === self.webView, let pageLoad else { return }
        self.pageLoad = nil
        dropWebView()
        pageLoad.resume(throwing: WebRendererError.loadFailed(error.localizedDescription))
    }

    /// The job that was running fails; the next one gets a new web view and
    /// starts from its own input, which the caller still holds, so nothing
    /// depends on state the old page kept.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        dropWebView()
        interrupt?(.processTerminated)
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }
}

/// Serves a renderer's declared files from memory under
/// `berrydb-renderer://<host>/<path>`.
final class WebRendererSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    let host: String
    let contentSecurityPolicy: String?
    /// Read once at creation and never changed, which is what makes sharing
    /// the handler across threads safe.
    private let contents: [String: Data]
    /// The first declared file that is absent or fails `verify`.
    let missingAsset: String?

    init(
        host: String, files: [String: URL?], verify: ([String: Data]) -> String?,
        contentSecurityPolicy: String?
    ) {
        self.host = host
        self.contentSecurityPolicy = contentSecurityPolicy
        var contents: [String: Data] = [:]
        var missing: String?
        for (path, url) in files.sorted(by: { $0.key < $1.key }) {
            if let url, let data = try? Data(contentsOf: url) {
                contents[path] = data
            } else if missing == nil {
                missing = path
            }
        }
        if missing == nil { missing = verify(contents) }
        self.contents = contents
        missingAsset = missing
    }

    /// The bytes served for `url`, or nil for a 404: another scheme or host,
    /// or a path the renderer did not declare. An HTML file gets the policy
    /// in a `<meta>` element too.
    func response(for url: URL) -> (data: Data, mimeType: String)? {
        guard url.scheme == SandboxedWebRenderer.scheme, url.host == host,
              url.query == nil, url.fragment == nil else { return nil }
        let path = String(url.path.drop(while: { $0 == "/" }))
        guard let data = contents[path] else { return nil }
        switch (path as NSString).pathExtension {
        case "html":
            guard let contentSecurityPolicy,
                  let html = String(data: data, encoding: .utf8),
                  let head = html.range(of: "<head>") else { return (data, "text/html") }
            let meta = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(contentSecurityPolicy)\">"
            return (Data(html.replacingCharacters(in: head, with: "<head>" + meta).utf8), "text/html")
        case "js":
            return (data, "text/javascript")
        case "css":
            return (data, "text/css")
        default:
            return (data, "application/octet-stream")
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        var headers = ["Cache-Control": "no-store"]
        let status: Int
        let body: Data
        if let (data, mimeType) = response(for: url) {
            status = 200
            body = data
            headers["Content-Type"] = mimeType + (mimeType.hasPrefix("text/") ? "; charset=utf-8" : "")
            if let contentSecurityPolicy { headers["Content-Security-Policy"] = contentSecurityPolicy }
        } else {
            status = 404
            body = Data()
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            task.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
