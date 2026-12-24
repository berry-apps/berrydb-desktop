import BerryDriverKit
import Foundation

@testable import BerryCore

/// The plans of one statement of `PostgresPlanWorkload`, as a server sent
/// them. A file holds the server's version and the statement, then the
/// documents, each behind a line with its kind. Written by
/// `PostgresPlanServerTests` and never by hand.
struct PostgresPlanFixture: Sendable {
    var version: String
    var estimated: String
    var measured: String

    static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
    /// The folders below it, one for each server.
    static let servers = ["postgres16", "postgres19"]

    private static func file(_ name: String, _ server: String) -> URL {
        folder.appendingPathComponent(server).appendingPathComponent("\(name).txt")
    }

    init(version: String, estimated: String, measured: String) {
        self.version = version
        self.estimated = estimated
        self.measured = measured
    }

    init(_ name: String, _ server: String) throws {
        let text = try String(contentsOf: Self.file(name, server), encoding: .utf8)
        let parts = text.components(separatedBy: ["\n== estimated ==\n", "\n== measured ==\n"])
        guard parts.count == 3, let version = parts[0].split(separator: "\n").first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.init(version: String(version), estimated: parts[1], measured: parts[2])
    }

    func write(_ name: String, _ server: String, statement: String) throws {
        try "\(version)\n\(statement)\n== estimated ==\n\(estimated)\n== measured ==\n\(measured)\n"
            .write(to: Self.file(name, server), atomically: true, encoding: .utf8)
    }

    static func raw(_ document: String) -> RawPlan {
        RawPlan(
            format: .postgresJSON, columns: [ColumnMeta(name: "QUERY PLAN", declaredType: "JSON")],
            rows: [[.json(document)]]
        )
    }
}

extension String {
    /// The text between any of `separators`.
    fileprivate func components(separatedBy separators: [String]) -> [String] {
        separators.reduce([self]) { parts, separator in parts.flatMap { $0.components(separatedBy: separator) } }
    }
}

extension PlanStep {
    /// As `PostgresPlanWorkload.Statement.slowStep` names a step.
    var testName: String { [nativeName, object?.name].compactMap(\.self).joined(separator: " ") }
}
