import BerryDriverKit
import BerryDriverTestKit
import Foundation

@testable import BerryCore
@testable import BerryUI

/// A plan that a server sent as one document, in the results pane.
@MainActor
enum PlanPicture {
    /// One of the answers that `BerryCoreTests` keep.
    static func document(_ name: String, in server: String) throws -> String {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../BerryCore/Tests/Plans/Fixtures/\(server).txt")
        let part = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n== ").first { $0.hasPrefix(name + " ") }
        guard let part, let end = part.firstIndex(of: "\n") else { throw CocoaError(.fileReadCorruptFile) }
        return part[end...].trimmingCharacters(in: .newlines)
    }

    /// The texts of one language.
    static func bundle(_ language: String) throws -> Bundle {
        let path = berryModuleBundle.path(forResource: language, ofType: "lproj")
        guard let bundle = path.flatMap(Bundle.init(path:)) else { throw CocoaError(.fileNoSuchFile) }
        return bundle
    }

    static func buffer(_ document: String) async -> ResultBuffer {
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns([ColumnMeta(name: "EXPLAIN", declaredType: "")]))
            continuation.yield(.rows([[.text(document)]]))
            continuation.finish()
        })
        await buffer.waitUntilFinished()
        return buffer
    }

    /// Saved only on request (`ViewSnapshot`).
    static func write(
        _ name: String, _ document: String, of statement: String, format: PlanFormat, driver: DriverID, engine: String,
        objects: [SchemaObject] = [], schema: PlanSchema = PlanSchema(), leavesOutValues: Bool = false
    ) async throws {
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: driver, name: "Shop"),
            connection: RecordedConnection(matching: .contains), capabilities: Capabilities(explain: true),
            dialect: TestSQLDialect(), driverDisplayName: engine, tunnel: nil, recordHistory: false
        )
        let raw = RawPlan(format: format, columns: [ColumnMeta(name: "EXPLAIN", declaredType: "")], rows: [[.text(document)]])
        var plan = PlanResult(statement: statement, session: session, missingRowLimit: 1_000)
        plan.isForAnyValue = leavesOutValues
        plan.canBeMeasured = leavesOutValues
        plan.reading = await PlanResult.read(raw, statement: statement, objects: objects, schema: schema, driver: driver)
        try await ViewSnapshot.write(
            "plan-\(name)", size: NSSize(width: 1_100, height: 360),
            PlanResultView(plan: plan, buffer: buffer(document), showsOriginal: false)
        )
    }
}
