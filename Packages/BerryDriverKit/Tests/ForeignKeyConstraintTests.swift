import BerryDriverKit
import BerryDriverTestKit
import Testing

/// A driver written before whole foreign keys were part of the contract.
private struct ListingIntrospector: Introspector {
    func databases() async throws -> [DatabaseInfo] { [] }
    func objects(in database: String?) async throws -> [SchemaObject] { [] }
    func tableDetail(_ ref: TableRef) async throws -> TableDetail {
        TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: [])
    }
    func tableStats(_ ref: TableRef) async throws -> TableStats {
        TableStats(estimatedRowCount: nil, sizeBytes: nil, engine: nil, comment: nil)
    }
    func ddl(of object: SchemaObject) async throws -> String { "" }
    func objectSummaries(scope: SchemaScope) async throws -> [SchemaObjectSummary] {
        [
            SchemaObjectSummary(ref: TableRef(database: "shop", name: "orders", catalog: "main"), kind: .table, fingerprint: "1"),
            SchemaObjectSummary(ref: TableRef(database: "shop", name: "recent"), kind: .view, fingerprint: nil),
        ]
    }
}

@Suite("Whole foreign keys")
struct ForeignKeyConstraintTests {
    private static let customers = TableRef(database: "shop", name: "customers")
    private static let addresses = TableRef(database: "shop", name: "addresses")
    private static let orders = TableRef(database: "sales", name: "orders")

    private static let addressOwner = ForeignKeyConstraint(
        source: addresses, target: customers, name: "addresses_customer", ordinal: 0,
        pairs: [.init(column: "customer_id", referencedColumn: "id")], isEnforced: true, isValidated: true
    )
    private static let orderCustomer = ForeignKeyConstraint(
        source: orders, target: customers, name: "orders_customer", ordinal: 0,
        pairs: [.init(column: "customer_id", referencedColumn: "id")], isEnforced: true, isValidated: true
    )
    private static let orderAddress = ForeignKeyConstraint(
        source: orders, target: addresses, name: "orders_address", ordinal: 0,
        pairs: [.init(column: "address_id", referencedColumn: "id")], isEnforced: true, isValidated: true
    )

    /// An empty list would read as a table without foreign keys.
    @Test func aDriverWithoutThemSaysSoInsteadOfListingNone() async throws {
        let introspector: any Introspector = ListingIntrospector()
        let error = await #expect(throws: DriverError.self) {
            _ = try await introspector.foreignKeyConstraints(.touching([Self.orders]))
        }
        guard case .unsupported = error else {
            Issue.record("expected .unsupported, got \(String(describing: error))")
            return
        }
    }

    @Test func tableRefsDefaultToTheListedTablesWithoutViewsOrCatalog() async throws {
        let introspector: any Introspector = ListingIntrospector()
        #expect(try await introspector.tableRefs(in: .allUserSchemas) == [TableRef(database: "shop", name: "orders")])
    }

    @Test func aTableDetailDoesNotKnowItsUniqueKeysUntilTold() {
        let ref = Self.customers
        #expect(TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: []).uniqueKeys == nil)
        let keys = [UniqueKey(name: "customers_pkey", columns: ["id"])]
        #expect(TableDetail(ref: ref, columns: [], indexes: [], foreignKeys: [], uniqueKeys: keys).uniqueKeys == keys)
    }

    @Test func aRecordedConnectionAnswersByReachAndRecordsEachRead() async throws {
        let connection = RecordedConnection(
            scopesReads: true, foreignKeys: [Self.addressOwner, Self.orderCustomer, Self.orderAddress]
        )
        let introspector = connection.introspector

        #expect(try await introspector.foreignKeyConstraints(.touching([Self.addresses])) == [Self.addressOwner, Self.orderAddress])
        #expect(try await introspector.foreignKeyConstraints(.from([Self.addresses])) == [Self.addressOwner])
        #expect(try await introspector.foreignKeyConstraints(.inScope(.schemas(["sales"]))) == [Self.orderCustomer, Self.orderAddress])
        let all = try await connection.withCatalogReads {
            try await introspector.foreignKeyConstraints(.inScope(.allUserSchemas))
        }
        #expect(all.count == 3)

        #expect(connection.calls.map(\.entryPoint) == [
            .foreignKeyConstraints(.touching([Self.addresses])), .foreignKeyConstraints(.from([Self.addresses])),
            .foreignKeyConstraints(.inScope(.schemas(["sales"]))), .foreignKeyConstraints(.inScope(.allUserSchemas)),
        ])
        #expect(connection.calls.map(\.scope) == [nil, nil, nil, connection.openedScopes.first])
        #expect(connection.statements.isEmpty)
    }

    @Test func aRecordedConnectionWithoutScriptedKeysRefusesAndStillRecords() async throws {
        let connection = RecordedConnection()
        await #expect(throws: DriverError.self) {
            _ = try await connection.introspector.foreignKeyConstraints(.from([Self.orders]))
        }
        #expect(connection.calls.map(\.entryPoint) == [.foreignKeyConstraints(.from([Self.orders]))])
    }
}

@Suite("Foreign keys of SQLite")
struct SQLiteKeysTests {
    /// A server answers with these rows, so the position can be any number.
    @Test func aKeyWithoutColumnsMeansThePrimaryKeyAsFarAsItGoes() async throws {
        let keys = SQLiteKeys(dialect: SQLiteDialect()) { sql in
            guard sql.contains("pragma_foreign_key_list") else {
                return [
                    [.text("customers"), .text("id"), .int(2)], [.text("customers"), .text("region"), .int(1)],
                    [.text("customers"), .text("name"), .int(0)],
                ]
            }
            return [("region", Int64(0)), ("customer", 1), ("other", .max)].map { column, position -> [BerryValue] in
                [.text("orders"), .int(0), .int(position), .text("customers"), .text(column), .null, .text("NO ACTION"), .text("NO ACTION")]
            }
        }
        let key = try #require(try await keys.foreignKeys(.inScope(.allUserSchemas)).first)
        #expect(key.pairs == [
            .init(column: "region", referencedColumn: "region"), .init(column: "customer", referencedColumn: "id"),
            .init(column: "other", referencedColumn: nil),
        ])
    }
}
