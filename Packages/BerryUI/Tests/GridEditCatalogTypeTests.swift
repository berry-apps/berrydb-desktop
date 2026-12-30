import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Both grids that edit rows hand the catalog's column types to the dialect
/// that writes the key of a statement.
@MainActor
@Suite("Grid edits know the catalog's column types")
struct GridEditCatalogTypeTests {
    private static let ref = TableRef(name: "t")

    private func session() -> Session {
        let detail = TableDetail(
            ref: Self.ref,
            columns: [
                ColumnInfo(name: "k", declaredType: "varchar", isNullable: false, defaultValue: nil, isPrimaryKey: true),
            ],
            indexes: [], foreignKeys: []
        )
        return Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .sqlserver, name: "types"),
            connection: PagedConnection(columns: ["k"], rows: [[.text("a")]], detail: detail),
            capabilities: Capabilities(), dialect: TypeNamingDialect(), driverDisplayName: "Types", tunnel: nil,
            recordHistory: false
        )
    }

    @Test func tableTabPassesTheCatalogType() async {
        let session = session()
        let state = TableTabState(object: SchemaObject(kind: .table, name: "t"))
        state.load(session: session, catalog: SchemaCatalog(session: session))
        await state.buffer.waitUntilFinished()
        while !state.detailLoaded { await Task.yield() }
        state.stageDeleteRows([0])
        #expect(state.previewStatements(session: session) == ["DELETE FROM t WHERE k = 'a' as varchar"])
    }

    @Test func editorResultPassesTheCatalogType() async {
        let session = session()
        let sql = "SELECT * FROM t"
        let buffer = ResultBuffer()
        buffer.consume(QueryService.execute(sql, on: session, autoLimit: nil))
        let state = ResultEditState()
        await state.resolve(
            sql: sql, buffer: buffer, objects: [SchemaObject(kind: .table, name: "t")],
            catalog: SchemaCatalog(session: session)
        )
        state.stageDeleteRows([0])
        #expect(state.previewStatements(session: session) == ["DELETE FROM t WHERE k = 'a' as varchar"])
    }
}

/// Writes the catalog type it was given after the literal.
private struct TypeNamingDialect: SQLDialect {
    func quoteIdentifier(_ identifier: String) -> String { identifier }
    func limitClause(_ limit: Int) -> String { "LIMIT \(limit)" }
    func stringLiteral(_ s: String) -> String { "'\(s)'" }
    func plainQuotedString(_ s: String) -> String { stringLiteral(s) }
    func likePattern(_ value: String, match: LikeMatch) -> LikePattern? { nil }
    var transactions: TransactionDialect { .none }
    func literal(_ value: BerryValue, catalogType: String?) -> String {
        "\(literal(value)) as \(catalogType ?? "unknown")"
    }
}
