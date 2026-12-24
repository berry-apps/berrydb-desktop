import Foundation
import Testing
@testable import BerryUI

/// Draws the Mermaid text of every sample diagram, among them one whose names
/// are written to break out of their place. `TextFixtureTests` keeps the files
/// equal to what `MermaidWriter` writes.
@MainActor
@Suite("Mermaid text of diagrams", .serialized)
struct DiagramTextDrawingTests {
    struct Fixture: CustomTestStringConvertible, Sendable {
        let name: String
        let source: String
        var testDescription: String { name }
    }

    nonisolated static let fixtures: [Fixture] = {
        guard let directory = Bundle.module.url(forResource: "DiagramText", withExtension: nil, subdirectory: "Fixtures"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "mmd" }.sorted { $0.path < $1.path }.compactMap { file in
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return Fixture(name: file.deletingPathExtension().lastPathComponent, source: source)
        }
    }()

    @Test func theSamplesAreThere() {
        #expect(Self.fixtures.count >= 20)
        #expect(Self.fixtures.contains { $0.name == "hostile-names" })
    }

    @Test(arguments: fixtures) func theTextIsDrawn(_ fixture: Fixture) async throws {
        let renderer = MermaidRenderer(timeout: MermaidRendererTests.jobLimit)
        let rendering = try await renderer.render(source: fixture.source, isDark: false)
        #expect(rendering.diagramType == "er")
        #expect(rendering.size.width > MermaidRenderer.minimumSide && rendering.size.height > MermaidRenderer.minimumSide)
        // By element: a name in an attribute keeps its "<" on macOS 15.
        let elements = Set(rendering.svg.matches(of: /<([A-Za-z][\w:-]*)(?:[^">]|"[^"]*")*>/).map { $0.1.lowercased() })
        #expect(elements.contains("svg"))
        #expect(elements.isDisjoint(with: ["img", "image", "script", "foreignobject", "iframe"]), "\(elements)")
    }
}
