import BerryCore
import BerryDriverKit
import BerryStore
import Testing

@testable import BerryGraph

/// Compares two databases, or two schemas of one, and runs the script for the
/// second.
struct SchemaScriptRun {
    struct Side {
        let session: Session
        let schema: String?
    }

    struct Made {
        let builder: SchemaScriptBuilder
        let script: SchemaScript
    }

    let source: Side
    let target: Side
    let driver: DriverID
    var version = ""

    static func exec(_ statements: [String], on session: Session) async throws {
        for sql in statements {
            do {
                for try await _ in session.connection.execute(sql) {}
            } catch {
                Issue.record("\(sql)")
                throw error
            }
        }
    }

    /// Gives a table, or a view where the server has comments of them, a
    /// comment. Not by `CommentEdit`, which the scripts are written with.
    static func comment(on kind: String, _ name: String, in schema: String, _ text: String, _ driver: DriverID) -> String {
        switch driver {
        case .postgres: "COMMENT ON \(kind) \(schema).\(name) IS '\(text)'"
        case .sqlserver: "EXEC sp_addextendedproperty 'MS_Description', N'\(text)', 'SCHEMA', '\(schema)', '\(kind)', '\(name)'"
        default: "ALTER TABLE \(schema).\(name) COMMENT = '\(text)'"
        }
    }

    /// Runs a whole text as a client would, statement by statement.
    static func exec(text: String, _ driver: DriverID, on session: Session) async throws {
        try await exec(try StatementSplitter.split(text, driver: driver).map(\.sql), on: session)
    }

    /// The first value of the first row.
    static func value(_ sql: String, on session: Session) async throws -> String? {
        var value: String?
        for try await event in session.connection.execute(sql) {
            if value == nil, case .rows(let rows) = event { value = rows.first?.first?.displayString }
        }
        return value
    }

    private func reader(_ side: Side) throws -> SchemaSnapshotReader {
        let engine = try #require(SchemaSnapshot.Engine(driver: driver, version: version))
        let introspector = try #require(side.session.connection.introspector as? any TableRulesReading)
        return SchemaSnapshotReader(introspector: introspector, engine: engine, version: version)
    }

    func snapshot(_ side: Side) async throws -> SchemaSnapshot {
        try await reader(side).read(schemas: side.schema.map { [$0] })
    }

    func comparison(_ one: SchemaSnapshot, _ other: SchemaSnapshot) throws -> SchemaComparison {
        try SchemaComparison(source: one, target: other, settings: .init(
            sourceSchemas: source.schema.map { [$0] }, targetSchemas: target.schema.map { [$0] }
        ))
    }

    /// The script for what `choose` takes out of all differences.
    func script(_ choose: (SchemaScriptBuilder) -> Set<SchemaScriptItem.ID>) async throws -> Made {
        let one = try await snapshot(source)
        let other = try await snapshot(target)
        let builder = SchemaScriptBuilder(
            comparison: try comparison(one, other), source: one, target: other, driver: driver, dialect: target.session.dialect
        )
        let chosen = choose(builder)
        var designs: [SchemaObjectKey: TableDesign] = [:]
        for key in builder.tables(for: chosen) {
            let ref = TableRef(database: key.database, name: key.name)
            designs[key] = try await TableDesign.load(ref, from: target.session.connection.introspector)
        }
        let now = try await reader(target).read(named: builder.reading(for: chosen))
        #expect(builder.isCurrent(now, for: chosen))
        let script = try #require(builder.script(for: chosen, read: designs))
        return Made(builder: builder, script: script)
    }

    /// What differs, but for the order of the columns.
    func differences(_ one: SchemaSnapshot, _ other: SchemaSnapshot) throws -> [String] {
        try comparison(one, other).entries.filter { $0.outcome != .equal }.compactMap { entry in
            if let definition = entry.definition, entry.rules.isEmpty, entry.source != nil, entry.target != nil {
                let isOnlyOrder = definition.columnsReordered && definition.columnsAdded.isEmpty && definition.columnsRemoved.isEmpty
                    && definition.columnsChanged.isEmpty
                if isOnlyOrder { return nil }
            }
            return "\(entry.id.name) \(entry.outcome): \(String(describing: entry.definition)) \(entry.rules)"
        }
    }

    /// Runs the script with every difference chosen and sees that none is
    /// left, then runs the way back and sees that the target is as it was.
    func thereAndBack() async throws {
        let before = try await snapshot(target)
        let made = try await script { Set($0.items.map(\.id)) }
        #expect(made.script.left.isEmpty, "\(made.script.left)")
        try await Self.exec(made.script.statements.map(\.sql), on: target.session)
        let after = try differences(try await snapshot(source), try await snapshot(target))
        #expect(after.isEmpty, "\(after)")

        #expect(!made.script.isWayBackPartial)
        try await Self.exec(made.script.wayBack.map(\.sql), on: target.session)
        let restored = try SchemaComparison(source: before, target: try await snapshot(target))
        let changed = restored.entries.filter { !($0.definition?.columnsAdded ?? []).isEmpty || !($0.definition?.columnsChanged ?? []).isEmpty
            || !($0.definition?.columnsRemoved ?? []).isEmpty || !$0.rules.isEmpty || $0.source == nil || $0.target == nil }
        #expect(changed.isEmpty, "\(changed.map { "\($0.id.name): \(String(describing: $0.definition)) \($0.rules)" })")
    }
}
