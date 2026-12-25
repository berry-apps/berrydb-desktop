import BerryCore
import BerryDiagram
import CryptoKit
import Foundation
import WebKit

/// One drawn diagram: the SVG Mermaid produced, the same drawing as a
/// one-page vector PDF, its size in points, and Mermaid's name for the
/// diagram type.
struct MermaidRendering: Sendable, Equatable {
    let svg: String
    let pdf: Data
    let size: CGSize
    let diagramType: String

    /// For a file or another app: on white, since the lines and texts are
    /// those of the light theme. Links are not taken over: Core Graphics
    /// draws the page without its annotations.
    var picture: DiagramPicture {
        DiagramPicture(size: size) { [pdf, size] context, _ in
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(origin: .zero, size: size))
            guard let data = CGDataProvider(data: pdf as CFData), let page = CGPDFDocument(data)?.page(at: 1) else { return }
            context.concatenate(page.getDrawingTransform(.mediaBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
        }
    }
}

/// Why a diagram has no drawing. `message` is shown as plain text.
enum MermaidRenderError: Error, Equatable, Sendable {
    /// Mermaid refused the source; the message is Mermaid's own, which
    /// quotes the source around the failure point.
    case invalidSource(String)
    case timedOut
    case rendererMissing
    case rendererFailed(String)

    var message: String {
        switch self {
        case .invalidSource(let message): message
        case .timedOut: L("Diagram took too long to render")
        case .rendererMissing: L("The diagram renderer is missing from this copy of the app")
        case .rendererFailed(let detail): L("The diagram renderer stopped: \(detail)")
        }
    }
}

/// Draws Mermaid diagrams with the vendored mermaid.min.js in one shared
/// `SandboxedWebRenderer`, so every diagram in every chat thread and tab
/// uses a single web view and web content process instead of one per
/// diagram, and the script is parsed once instead of once per diagram.
///
/// Results, failures included, are kept per source and appearance: a
/// transcript re-creating its views draws from memory, and a source that
/// timed out is not run again until "Render Again" asks for it.
@MainActor
final class MermaidRenderer {
    static let shared = MermaidRenderer()

    /// Each side of a drawing is kept between these, in points. Below the
    /// minimum a diagram is unreadable; above the maximum the PDF is larger
    /// than any screen can use and than Core Graphics handles well. The page
    /// scales a larger drawing down to the maximum, keeping its proportions,
    /// so the PDF holds all of it.
    nonisolated static let minimumSide: CGFloat = 24
    nonisolated static let maximumSide: CGFloat = 20000

    /// The page may run only the renderer's own scripts, served by its scheme
    /// handler. Everything else stays inside the page: no remote image,
    /// font, style sheet, frame or fetch, and no inline script or event
    /// handler. Strict mode keeps an `<img>` with a remote `src` and a remote
    /// CSS `url()` in a label (observed with 10.9.3 and 11.17.2), and
    /// upstream names a content security policy as the only way to block
    /// every route a diagram has to the network
    /// (https://github.com/mermaid-js/mermaid/issues/7645). Inline styles
    /// stay allowed because Mermaid writes a `<style>` element and `style`
    /// attributes into every SVG. Images and fonts, `data:` URLs included,
    /// need no exception: every diagram type in `MermaidCorpusTests` draws
    /// under this policy without a violation. `form-action` and `base-uri`
    /// are listed because `default-src` does not cover them.
    static let contentSecurityPolicy = "default-src 'none'; script-src \(SandboxedWebRenderer.scheme):; "
        + "style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'"

    private struct Key: Hashable {
        let sourceDigest: SHA256.Digest
        let isDark: Bool

        init(source: String, isDark: Bool) {
            sourceDigest = SHA256.hash(data: Data(source.utf8))
            self.isDark = isDark
        }
    }

    let renderer: SandboxedWebRenderer
    private var results = BoundedCache<Key, Result<MermaidRendering, MermaidRenderError>>(capacity: 64)
    /// Images decoded from kept PDFs, so a view body re-evaluated while a
    /// transcript streams does not parse the PDF again.
    private var images = BoundedCache<Key, NSImage>(capacity: 64)
    private var inFlight: [Key: Task<Result<MermaidRendering, MermaidRenderError>, Never>] = [:]
    /// How many diagrams went to the web view, for tests of the cache.
    private(set) var renderCount = 0

    /// - Parameters:
    ///   - files: The renderer page's files; tests pass a missing one.
    ///   - scriptRecord: `mermaid-version.txt`, whose `sha256` line names the
    ///     only mermaid.min.js the renderer runs.
    init(
        files: [String: URL?] = MermaidRenderer.bundledFiles,
        scriptRecord: URL? = berryModuleBundle.url(forResource: "mermaid-version", withExtension: "txt"),
        contentSecurityPolicy: String? = MermaidRenderer.contentSecurityPolicy,
        timeout: Duration = .seconds(10),
        configure: @escaping (WKWebViewConfiguration) -> Void = { _ in }
    ) {
        let expectedDigest = scriptRecord.flatMap(Self.recordedDigest(in:))
        renderer = SandboxedWebRenderer(
            name: "mermaid",
            files: files,
            verify: { contents in
                guard let expectedDigest, let script = contents["mermaid.min.js"] else { return "mermaid-version.txt" }
                let digest = SHA256.hash(data: script).map { String(format: "%02x", $0) }.joined()
                return digest == expectedDigest ? nil : "mermaid.min.js"
            },
            contentSecurityPolicy: contentSecurityPolicy,
            timeout: timeout,
            configure: configure
        )
    }

    nonisolated static var bundledFiles: [String: URL?] {
        [
            "index.html": berryModuleBundle.url(forResource: "mermaid-renderer", withExtension: "html"),
            "render.js": berryModuleBundle.url(forResource: "mermaid-renderer", withExtension: "js"),
            "mermaid.min.js": berryModuleBundle.url(forResource: "mermaid.min", withExtension: "js"),
        ]
    }

    /// The `sha256 <hex>` line of the provenance record.
    nonisolated static func recordedDigest(in record: URL) -> String? {
        guard let text = try? String(contentsOf: record, encoding: .utf8) else { return nil }
        let digests = text.split(separator: "\n").filter { $0.hasPrefix("sha256 ") }
        guard digests.count == 1 else { return nil }
        return String(digests[0].dropFirst("sha256 ".count))
    }

    /// A finished result for this source and appearance, if one is kept.
    func cachedResult(source: String, isDark: Bool) -> Result<MermaidRendering, MermaidRenderError>? {
        results[Key(source: source, isDark: isDark)]
    }

    /// The kept drawing as a vector image, if one is kept.
    func image(source: String, isDark: Bool) -> NSImage? {
        let key = Key(source: source, isDark: isDark)
        if let image = images[key] { return image }
        guard case .success(let rendering)? = results[key], let image = NSImage(data: rendering.pdf) else { return nil }
        images.insert(image, for: key)
        return image
    }

    /// Drops the kept result, so the next `render` draws again.
    func forget(source: String, isDark: Bool) {
        let key = Key(source: source, isDark: isDark)
        results.remove(key)
        images.remove(key)
    }

    func render(source: String, isDark: Bool) async throws -> MermaidRendering {
        try await result(source: source, isDark: isDark).get()
    }

    func result(source: String, isDark: Bool) async -> Result<MermaidRendering, MermaidRenderError> {
        let key = Key(source: source, isDark: isDark)
        if let kept = results[key] { return kept }
        if let running = inFlight[key] { return await running.value }
        let task = Task { @MainActor in
            await self.draw(source: source, isDark: isDark)
        }
        inFlight[key] = task
        let outcome = await task.value
        inFlight[key] = nil
        results.insert(outcome, for: key)
        return outcome
    }

    private func draw(source: String, isDark: Bool) async -> Result<MermaidRendering, MermaidRenderError> {
        renderCount += 1
        let interval = AIStreamSignposts.signposter.beginInterval("render mermaid")
        defer { AIStreamSignposts.signposter.endInterval("render mermaid", interval) }
        do {
            return .success(try await renderer.run { page in
                try await Self.draw(source: source, isDark: isDark, on: page)
            })
        } catch let error as MermaidRenderError {
            return .failure(error)
        } catch let error as WebRendererError {
            switch error {
            case .timedOut: return .failure(.timedOut)
            case .missingAsset: return .failure(.rendererMissing)
            case .processTerminated: return .failure(.rendererFailed(L("its process exited")))
            case .loadFailed(let detail): return .failure(.rendererFailed(detail))
            }
        } catch {
            return .failure(.rendererFailed(error.localizedDescription))
        }
    }

    private static func draw(source: String, isDark: Bool, on page: RendererPage) async throws -> MermaidRendering {
        let value = try await page.callAsyncJavaScript(
            "return await berryRender(source, options);",
            arguments: ["source": source, "options": ["dark": isDark, "maxSide": Double(maximumSide)]]
        )
        guard let reply = value as? [String: Any] else {
            throw MermaidRenderError.rendererFailed(L("no reply from the page"))
        }
        if let message = reply["error"] as? String { throw MermaidRenderError.invalidSource(message) }
        guard let svg = reply["svg"] as? String,
              let width = (reply["width"] as? NSNumber)?.doubleValue,
              let height = (reply["height"] as? NSNumber)?.doubleValue,
              let size = clampedSize(width: width, height: height) else {
            throw MermaidRenderError.rendererFailed(L("the diagram has no usable size"))
        }
        // The page places the SVG at its origin.
        let pdf = try await page.pdf(of: CGRect(origin: .zero, size: size))
        return MermaidRendering(svg: svg, pdf: pdf, size: size, diagramType: reply["type"] as? String ?? "")
    }

    /// `width` × `height` kept between `minimumSide` and `maximumSide`, or
    /// nil when either is not a finite number.
    nonisolated static func clampedSize(width: Double, height: Double) -> CGSize? {
        guard width.isFinite, height.isFinite else { return nil }
        func clamp(_ value: Double) -> CGFloat { min(max(CGFloat(value), minimumSide), maximumSide) }
        return CGSize(width: clamp(width), height: clamp(height))
    }
}
