import Foundation
import Testing
import WebKit
@testable import BerryUI

/// Draws every diagram in `Fixtures/Mermaid` through `MermaidRenderer` and
/// checks it against its `.expect` file: `rendered`, or `failed:` followed
/// by the start of the message the user sees. A new Mermaid release must
/// keep this corpus passing before it ships.
///
/// - `a-*`: diagram types, the seven the assistant is told to use first.
/// - `b-*`: types and syntax the assistant is told not to use, and sources
///   that are not a diagram Mermaid knows.
/// - `c-*`: hostile sources: markup and event handlers in labels,
///   directives that try to lower the security level or loosen the
///   sanitizer, CSS that escapes the diagram or loads a remote URL,
///   `javascript:` links, and the endless-loop shapes of the Gantt and XY
///   chart advisories. Their script, when it runs, posts to the `probe`
///   message handler, which must never hear from them.
///
/// Diagram source reaches the renderer from model output, so these are the
/// cases it has to hold against.
@MainActor
@Suite("Mermaid fixture corpus", .serialized)
struct MermaidCorpusTests {
    struct Fixture: CustomTestStringConvertible, Sendable {
        let name: String
        let source: String
        let expectation: String
        var testDescription: String { name }
    }

    nonisolated static let fixtures: [Fixture] = {
        guard let directory = Bundle.module.url(forResource: "Mermaid", withExtension: nil, subdirectory: "Fixtures"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".mmd") }.sorted().compactMap { file in
            let name = String(file.dropLast(".mmd".count))
            guard let source = try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8),
                  let expectation = try? String(
                      contentsOf: directory.appendingPathComponent(name + ".expect"), encoding: .utf8
                  ) else { return nil }
            return Fixture(name: name, source: source, expectation: expectation.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }()

    nonisolated static func fixture(_ name: String) -> Fixture {
        fixtures.first { $0.name == name }!
    }

    /// Recorded in the page before any of its own script runs: every content
    /// security policy violation, as "<directive> <blocked URI>", and every
    /// element that carried an `on…` attribute at any moment.
    private static let recorder = """
        window.cspViolations = [];
        document.addEventListener('securitypolicyviolation', (e) => {
          window.cspViolations.push(e.violatedDirective + ' ' + e.blockedURI);
        });
        window.inlineHandlers = [];
        const recordHandlers = (node) => {
          if (node.nodeType !== Node.ELEMENT_NODE) return;
          for (const el of [node, ...node.querySelectorAll('*')]) {
            for (const attr of el.attributes) {
              if (attr.name.toLowerCase().startsWith('on')) window.inlineHandlers.push(el.tagName + ' ' + attr.name);
            }
          }
        };
        new MutationObserver((records) => {
          for (const record of records) {
            if (record.type === 'attributes') recordHandlers(record.target);
            record.addedNodes.forEach(recordHandlers);
          }
        }).observe(document, { subtree: true, childList: true, attributes: true });
        """

    private func renderer(probe: ProbeMessages, contentSecurityPolicy: String? = MermaidRenderer.contentSecurityPolicy) -> MermaidRenderer {
        MermaidRenderer(
            contentSecurityPolicy: contentSecurityPolicy, timeout: MermaidRendererTests.jobLimit
        ) { configuration in
            probe.install(configuration)
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.recorder, injectionTime: .atDocumentStart, forMainFrameOnly: true
            ))
        }
    }

    private func outcome(_ result: Result<MermaidRendering, MermaidRenderError>) -> String {
        switch result {
        case .success: "rendered"
        case .failure(let error): "failed:" + error.message
        }
    }

    /// Evaluates `expression` in the renderer's page and returns it as a string.
    private func page(_ expression: String, in renderer: MermaidRenderer) async throws -> String? {
        try await renderer.renderer.run { page in
            try await page.callAsyncJavaScript("return String(\(expression))") as? String
        }
    }

    /// Lets an injected element's event handlers fire (an `<img onerror>`
    /// fires after its load fails) before the probe is read.
    private func settle() async throws {
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    @Test func corpusIsPresent() {
        #expect(Self.fixtures.count >= 40)
        for fixture in Self.fixtures {
            #expect(fixture.expectation == "rendered" || fixture.expectation.hasPrefix("failed:"), "\(fixture.name)")
        }
    }

    @Test func everyFixtureMatchesItsExpectation() async throws {
        let probe = ProbeMessages()
        let renderer = renderer(probe: probe)
        for fixture in Self.fixtures {
            let actual = outcome(await renderer.result(source: fixture.source, isDark: false))
            if fixture.expectation == "rendered" {
                #expect(actual == "rendered", "\(fixture.name): \(actual)")
            } else {
                #expect(actual.hasPrefix(fixture.expectation), "\(fixture.name): \(actual)")
            }
        }
        try await settle()
        #expect(probe.messages.isEmpty, "a fixture ran script: \(probe.messages)")
    }

    // MARK: - Hostile input

    nonisolated static let hostile = fixtures.filter { $0.name.hasPrefix("c-") }

    /// Control for the probe: a call the host makes in the page reaches it,
    /// so a silent probe below means the payloads did not run, not that the
    /// probe was never wired.
    private func expectProbeReachable(_ renderer: MermaidRenderer, _ probe: ProbeMessages) async throws {
        _ = try await page("window.webkit.messageHandlers.probe.postMessage('control')", in: renderer)
        try await waitUntil { probe.messages.contains("control") }
        #expect(probe.messages == ["control"])
    }

    @Test func hostileLabelsRunNoScript() async throws {
        let probe = ProbeMessages()
        let renderer = renderer(probe: probe)
        for fixture in Self.hostile {
            _ = await renderer.result(source: fixture.source, isDark: false)
            try await settle()
            #expect(probe.messages.isEmpty, "\(fixture.name) ran script: \(probe.messages)")
            #expect(try await page("JSON.stringify(window.inlineHandlers)", in: renderer) == "[]", "\(fixture.name)")
        }
        try await expectProbeReachable(renderer, probe)
    }

    /// The same payloads with no content security policy at all: Mermaid's
    /// sanitizer stops them by itself. This test passes with a loose
    /// security level and HTML labels too, so it does not show the strict
    /// level is in force; `directiveCannotLowerSecurityLevel` does.
    @Test func sanitizerBlocksPayloadsWithCSPDisabled() async throws {
        let probe = ProbeMessages()
        let renderer = renderer(probe: probe, contentSecurityPolicy: nil)
        for fixture in Self.hostile {
            _ = await renderer.result(source: fixture.source, isDark: false)
            try await settle()
            #expect(probe.messages.isEmpty, "\(fixture.name) ran script without the policy: \(probe.messages)")
        }
        try await expectProbeReachable(renderer, probe)
    }

    @Test func directiveCannotLowerSecurityLevel() async throws {
        let probe = ProbeMessages()
        let renderer = renderer(probe: probe)
        for name in ["c-init-loose", "c-frontmatter-loose", "c-dompurify-config"] {
            let rendering = try await renderer.render(source: Self.fixture(name).source, isDark: false)
            #expect(!rendering.svg.contains("onclick"), "\(name)")
            #expect(!rendering.svg.contains("onerror"), "\(name)")
            #expect(try await page("document.querySelectorAll('#diagram img, #diagram b, #diagram foreignObject').length", in: renderer) == "0", "\(name)")
            #expect(try await page("mermaid.mermaidAPI.getConfig().securityLevel", in: renderer) == "strict", "\(name)")
        }
        try await settle()
        #expect(probe.messages.isEmpty)
    }

    @Test func directiveCannotRaiseMaxTextSizeOrMaxEdges() async throws {
        let renderer = MermaidRenderer(timeout: MermaidRendererTests.jobLimit)
        // Over 50,000 characters, with a directive asking for more.
        let nodes = (0..<3000).map { "  N\($0)[Node number \($0)]" }.joined(separator: "\n")
        let long = "%%{init: {\"maxTextSize\": 10000000}}%%\nflowchart LR\n" + nodes
        #expect(long.count > 50_000)
        let longResult = await renderer.result(source: long, isDark: false)
        #expect(outcome(longResult).hasPrefix("failed:Maximum text size in diagram exceeded"), "\(outcome(longResult))")

        // 501 edges in a short source, with a directive asking for more.
        let edges = (0..<501).map { "  E\($0) --> E\($0 + 1)" }.joined(separator: "\n")
        let many = "%%{init: {\"maxEdges\": 100000}}%%\nflowchart LR\n" + edges
        #expect(many.count < 50_000)
        let manyResult = await renderer.result(source: many, isDark: false)
        #expect(outcome(manyResult).hasPrefix("failed:Edge limit exceeded"), "\(outcome(manyResult))")

        // The same edge count without the directive fails the same way, and
        // 500 edges draw.
        let allowed = "flowchart LR\n" + (0..<500).map { "  E\($0) --> E\($0 + 1)" }.joined(separator: "\n")
        #expect(outcome(await renderer.result(source: allowed, isDark: false)) == "rendered")
    }

    /// ELK is a separate package since Mermaid 11 and is not in
    /// mermaid.min.js (https://github.com/mermaid-js/mermaid/releases/tag/v11.0.0);
    /// the layout key is also locked, so the diagram is laid out by dagre.
    @Test func elkLayoutDirectiveFallsBackToDagre() async throws {
        let renderer = MermaidRenderer(timeout: MermaidRendererTests.jobLimit)
        for name in ["b-layout-elk-frontmatter", "b-flowchart-elk"] {
            let rendering = try await renderer.render(source: Self.fixture(name).source, isDark: false)
            #expect(rendering.svg.contains(">A<") || rendering.svg.contains(">A</"), "\(name)")
            #expect(try await page("document.querySelectorAll('#diagram svg .node').length", in: renderer) == "3", "\(name)")
        }
    }

    /// The app picks the theme from its appearance, and a diagram cannot
    /// switch it. Mermaid 11's default theme fills nodes with `#ECECFF`, the
    /// dark theme with `#1f2020`, and the forest theme with `#cde498`
    /// (https://github.com/mermaid-js/mermaid/tree/mermaid%4011.17.2/packages/mermaid/src/themes).
    @Test func renderedDiagramsUseClassicLookAndConfiguredTheme() async throws {
        let renderer = MermaidRenderer(timeout: MermaidRendererTests.jobLimit)
        let source = Self.fixture("a-flowchart-lr").source
        let light = try await renderer.render(source: source, isDark: false)
        let dark = try await renderer.render(source: source, isDark: true)
        #expect(light.svg.localizedCaseInsensitiveContains("#ECECFF"))
        #expect(dark.svg.localizedCaseInsensitiveContains("#1f2020"))
        let forest = try await renderer.render(source: "%%{init: {\"theme\": \"forest\"}}%%\n" + source, isDark: false)
        #expect(!forest.svg.localizedCaseInsensitiveContains("#cde498"))
        #expect(forest.svg.localizedCaseInsensitiveContains("#ECECFF"))
        // Every node and edge carries the look it was drawn with; the
        // style sheet names the other looks in selectors, so only the
        // attribute counts.
        for svg in [light.svg, dark.svg, forest.svg] {
            #expect(svg.contains(" data-look=\"classic\""))
            #expect(!svg.contains(" data-look=\"neo\""))
            #expect(!svg.contains(" data-look=\"handDrawn\""))
            #expect(!svg.contains("<foreignObject"), "labels are SVG text, not HTML")
        }
        let handDrawn = try await renderer.render(source: "%%{init: {\"look\": \"handDrawn\"}}%%\n" + source, isDark: false)
        #expect(!handDrawn.svg.contains(" data-look=\"handDrawn\""))
    }

    @Test func unsupportedTypeShowsMessageNotBlank() async throws {
        let renderer = MermaidRenderer(timeout: MermaidRendererTests.jobLimit)
        for name in ["b-unknown-type", "b-not-a-diagram"] {
            let result = await renderer.result(source: Self.fixture(name).source, isDark: false)
            guard case .failure(.invalidSource(let message)) = result else {
                Issue.record("\(name) did not fail with a message: \(result)")
                continue
            }
            #expect(message.contains("No diagram type detected"), "\(name): \(message)")
        }
    }

    // MARK: - Diagram types under the policy

    nonisolated static let types = fixtures.filter { $0.name.hasPrefix("a-") }

    /// Every diagram type draws in both appearances without tripping the
    /// content security policy and without Mermaid's error drawing.
    @Test(arguments: [false, true])
    func diagramTypeRendersUnderThePolicy(isDark: Bool) async throws {
        let probe = ProbeMessages()
        let renderer = renderer(probe: probe)
        for fixture in Self.types {
            let result = await renderer.result(source: fixture.source, isDark: isDark)
            #expect(outcome(result) == "rendered", "\(fixture.name): \(outcome(result))")
            #expect(try await page("document.querySelectorAll('#diagram .error-icon').length", in: renderer) == "0", "\(fixture.name)")
            #expect(try await page("JSON.stringify(window.cspViolations.splice(0))", in: renderer) == "[]", "\(fixture.name)")
        }
    }

    // MARK: - Network

    /// Strict mode keeps an `<img>` with a remote `src` and a `style` with a
    /// remote `url()` in a label (observed with 10.9.3 and 11.17.2). Whatever
    /// survives the sanitizer, the page reaches no server. Every source has
    /// to render, or the payload never reached the page. A flowchart `style`
    /// or `classDef` cannot carry `url()`: its grammar has no parentheses in
    /// a style value (11.17.2 fails to parse it), so the state diagram's
    /// `classDef`, which takes the rest of the line, carries it instead.
    ///
    /// The locked configuration alone keeps these from loading: the test
    /// passes with no content security policy too. That the policy blocks a
    /// remote load by itself is `SandboxedWebRendererTests
    /// .policyBlocksRemoteImageAndInlineHandler`.
    @Test func diagramCannotLoadRemoteResources() async throws {
        let server = try await LoopbackHTTPServer.start()
        defer { server.stop() }
        let renderer = MermaidRenderer(timeout: MermaidRendererTests.jobLimit)
        for source in [
            """
            flowchart LR
              A["<img src='\(server.url("/label-image"))'>"] --> B[Plain]
              C["<span style='background-image:url(\(server.url("/span-bg")))'>x</span>"]
              D["<style>@import url(\(server.url("/import")));</style>y"]
            """,
            """
            %%{init: {"htmlLabels": true, "themeCSS": ".node rect { fill: url(\(server.url("/theme-css"))) }"}}%%
            flowchart LR
              A["<img src='\(server.url("/html-label"))'>"] --> B
            """,
            """
            stateDiagram-v2
              classDef remote fill:url(\(server.url("/classdef")))
              [*] --> Idle
              class Idle remote
            """,
        ] {
            let result = await renderer.result(source: source, isDark: false)
            #expect(outcome(result) == "rendered", "\(outcome(result))")
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(server.requests.isEmpty, "the page reached the network: \(server.requests)")
    }

    // MARK: - Advisories

    /// GHSA-ghcm-xqfw-q4vr: a state diagram `classDef` could close the
    /// diagram's `<style>` and `<svg>` and place arbitrary elements in the
    /// page. Fixed in 10.9.6 and 11.15.0.
    @Test func stateClassDefCannotEscapeTheDiagram() async throws {
        let renderer = MermaidRenderer(timeout: MermaidRendererTests.jobLimit)
        _ = await renderer.result(source: Self.fixture("c-classdef-css-escape").source, isDark: false)
        #expect(try await page("document.getElementById('escaped-marker') === null", in: renderer) == "true")
    }

    /// GHSA-7rqq-prvp-x9jh: a sequence diagram label holding a KaTeX
    /// expression reached `innerHTML` unsanitized while its size was
    /// measured. Fixed in 10.9.4 and 11.10.0. The recorder sees an element
    /// with an `on…` attribute at any moment, even one removed again.
    @Test func sequenceLabelWithMathCannotRunScript() async throws {
        let probe = ProbeMessages()
        let renderer = renderer(probe: probe)
        _ = await renderer.result(source: Self.fixture("c-sequence-math-img").source, isDark: false)
        try await settle()
        #expect(try await page("JSON.stringify(window.inlineHandlers)", in: renderer) == "[]")
        #expect(probe.messages.isEmpty)
    }
}
