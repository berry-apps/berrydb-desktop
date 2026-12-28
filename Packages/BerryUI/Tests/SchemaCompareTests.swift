@testable import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryTunnel
@testable import BerryUI

/// Two small shops for the tests and the pictures of the comparison.
enum ComparedShops {
    typealias Column = SchemaDefinition.Column

    static func table(
        _ name: String, _ columns: [(String, String)], rules: TableRules = TableRules(), unread: SchemaSnapshot.Unread? = nil
    ) -> SchemaSnapshot.Object {
        let own = columns.map { Column(name: $0.0, type: $0.1, nullable: false, defaultValue: nil, primaryKey: false) }
        return SchemaSnapshot.Object(
            key: SchemaObjectKey(database: "public", name: name, kind: "table"),
            definition: unread == nil ? SchemaDefinition(columns: own, indexes: []) : nil, rules: unread == nil ? rules : nil, unread: unread
        )
    }

    static func snapshot(_ objects: [SchemaSnapshot.Object], version: String = "17.2") -> SchemaSnapshot {
        SchemaSnapshot(
            engine: .postgres, version: version, readAt: Date(timeIntervalSince1970: 0), schemas: ["public"], objects: objects,
            facts: CatalogFacts(database: "shop", collation: "C", seesEverything: true)
        )
    }

    static func profile(
        _ name: String, driver: String = "postgres", host: String? = nil, port: Int? = nil, database: String? = "shop"
    ) -> ConnectionProfile {
        ConnectionProfile(driverID: driver, name: name, host: host ?? name.lowercased(), port: port, database: database)
    }

    /// An empty database file. `run` is a second client that changes it.
    static func makeFile() throws -> URL {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("schema-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        return file
    }

    static func run(_ statement: String, on file: URL) async throws {
        let manager = ConnectionManager()
        let session = try await manager.open(ConnectionConfig.sqlite(path: file.path))
        for try await _ in session.connection.execute(statement) {}
        await manager.close(session.id)
    }
}

/// `DriverRegistry` is shared, so these run one after another.
@Suite("Reading both sides of a schema comparison", .serialized)
struct SchemaSidesReaderTests {
    private static let script = [
        "CREATE TABLE customers (id INTEGER PRIMARY KEY, email TEXT NOT NULL DEFAULT 'none' UNIQUE)",
        "CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers (id) ON DELETE CASCADE, total REAL CHECK (total > 0))",
        "CREATE INDEX orders_total ON orders (total DESC) WHERE total > 10",
        "CREATE VIEW big_orders AS SELECT id FROM orders WHERE total > 100",
    ]

    private func database(_ statements: [String], manager: ConnectionManager) async throws -> URL {
        DriverRegistry.register(SQLiteDriver.self)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("compare-\(UUID().uuidString).sqlite")
        try Data().write(to: file)
        let session = try await manager.open(ConnectionConfig.sqlite(path: file.path))
        for statement in statements { try await run(statement, on: session) }
        await manager.close(session.id)
        return file
    }

    private func run(_ sql: String, on session: Session) async throws {
        for try await _ in session.connection.execute(sql) {}
    }

    private func side(_ file: URL) -> SchemaSidesReader.Side {
        SchemaSidesReader.Side(config: .sqlite(path: file.path), profileID: nil, isProduction: true, schemas: nil)
    }

    private func closed(_ manager: ConnectionManager, butFor count: Int = 0) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while await manager.openSessionCount > count {
            guard ContinuousClock.now < deadline else {
                Issue.record("a connection of the comparison stays open")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func twoDatabasesFromOneScriptAreEqualAndUntouched() async throws {
        let manager = ConnectionManager()
        let one = try await database(Self.script, manager: manager), other = try await database(Self.script, manager: manager)
        defer { for file in [one, other] { try? FileManager.default.removeItem(at: file) } }
        let before = try [one, other].map { try Data(contentsOf: $0) }
        let sides = try await SchemaSidesReader(manager: manager).read(source: side(one), target: side(other), report: { _, _ in })
        let result = try SchemaComparison(source: sides.source, target: sides.target)
        #expect(result.entries.count == 3 && result.differences == 0 && result.isComplete, "\(result.entries.filter { $0.outcome != .equal })")
        try await closed(manager)
        #expect(try [one, other].map { try Data(contentsOf: $0) } == before)
    }

    @Test func whatDiffersIsFoundWhileATransactionIsOpen() async throws {
        let manager = ConnectionManager()
        var changed = Self.script
        changed[1] = changed[1].replacingOccurrences(of: "CASCADE", with: "SET NULL")
        changed[2] = changed[2].replacingOccurrences(of: "> 10", with: "> 20")
        let one = try await database(Self.script, manager: manager), other = try await database(changed, manager: manager)
        defer { for file in [one, other] { try? FileManager.default.removeItem(at: file) } }

        let user = try await manager.open(ConnectionConfig.sqlite(path: one.path))
        try await run("BEGIN", on: user)
        try await run("INSERT INTO customers (email) VALUES ('a')", on: user)
        let sides = try await SchemaSidesReader(manager: manager).read(source: side(one), target: side(other), report: { _, _ in })
        try await closed(manager, butFor: 1)
        // Fails when no transaction is open any more.
        try await run("ROLLBACK", on: user)
        await manager.close(user.id)

        let result = try SchemaComparison(source: sides.source, target: sides.target)
        #expect(result.entries.filter { $0.outcome == .different }.map(\.id.name) == ["orders"])
        let facts = result.entries.first { $0.id.name == "orders" }?.rules.flatMap(\.facts).map(\.name) ?? []
        #expect(Set(facts) == ["on_delete", "filter"])
    }

    @Test func theSideThatFailedIsNamed() async throws {
        let manager = ConnectionManager()
        let one = try await database([], manager: manager)
        defer { try? FileManager.default.removeItem(at: one) }
        let missing = one.deletingLastPathComponent().appendingPathComponent("missing-\(UUID().uuidString).sqlite")
        do {
            _ = try await SchemaSidesReader(manager: manager).read(source: side(one), target: side(missing), report: { _, _ in })
            Issue.record("a missing file was read")
        } catch let failure as SchemaSidesReader.SideFailure {
            #expect(failure.side == .target)
        }
        try await closed(manager)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    /// The driver can go on waiting for a server that is out of reach.
    @Test func aDroppedTunnelEndsTheReading() async throws {
        let (statuses, continuation) = AsyncStream<SSHTunnelStatus>.makeStream()
        continuation.yield(SSHTunnelStatus(phase: .connected))
        let answer = try await SchemaSidesReader.answer(whileConnected: statuses) { 1 }
        #expect(answer == 1)

        let (dropping, drop) = AsyncStream<SSHTunnelStatus>.makeStream()
        drop.yield(SSHTunnelStatus(phase: .connected))
        drop.yield(SSHTunnelStatus(phase: .connecting, problem: .ended(.connectionClosed)))
        let error = await #expect(throws: DriverError.self) {
            _ = try await SchemaSidesReader.answer(whileConnected: dropping) { () async throws -> Int in
                try await Task.sleep(for: .seconds(600))
                return 1
            }
        }
        #expect(error?.localizedDescription == DriverError.interrupted.localizedDescription)
    }
}

@MainActor private final class CallCount {
    var count = 0
}

@MainActor
@Suite("Schema comparison screen")
struct SchemaCompareModelTests {
    private let one = ComparedShops.profile("Dev"), other = ComparedShops.profile("Staging")

    private func makeModel(
        _ profiles: [ConnectionProfile]? = nil, storage: SchemaCompareModel.Storage = .init(), read: @escaping SchemaCompareModel.Read
    ) -> SchemaCompareModel {
        let all = profiles ?? [one, other]
        let model = SchemaCompareModel(
            source: all.first?.id, profiles: { all }, storedSchemas: { _ in ["public"] }, storage: storage, read: read
        )
        model.choose(all.last?.id, for: .target)
        return model
    }

    private func wait(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(240)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("the awaited condition never held")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private var snapshots: (source: SchemaSnapshot, target: SchemaSnapshot) {
        let source = [
            ComparedShops.table("customers", [("id", "integer"), ("email", "text")]), ComparedShops.table("coupons", [("id", "integer")]),
            ComparedShops.table("orders", [("id", "integer")]), ComparedShops.table("payroll", [], unread: .refused("permission denied")),
        ]
        let target = [
            ComparedShops.table("customers", [("id", "integer"), ("email_address", "text")]), ComparedShops.table("orders", [("id", "integer")]),
            ComparedShops.table("payroll", [("id", "integer")]),
        ]
        return (ComparedShops.snapshot(source), ComparedShops.snapshot(target))
    }

    @Test func theListShowsDifferencesAndCanBeSearched() async throws {
        let shops = snapshots
        let model = makeModel { _, _, _ in shops }
        model.compare()
        try await wait { model.phase == .done }
        #expect(model.sections.map(\.outcome) == [.onlyInSource, .different])
        #expect(model.selectedID?.name == "coupons")
        let outcome = try #require(model.outcome)
        #expect(!outcome.comparison.isComplete && SchemaCompareText.doubts(of: outcome.comparison, "Dev", "Staging").contains { $0.contains("Not complete: 1") })

        // A column that differs is found as well as a table.
        model.search = "EMAIL"
        #expect(model.sections.flatMap(\.rows).map(\.id.name) == ["customers"] && model.selected?.id.name == "customers")
        model.search = ""
        model.filter = .notCompared
        #expect(model.sections.flatMap(\.rows).map(\.id.name) == ["payroll"])
        model.filter = .all
        #expect(model.sections.flatMap(\.rows).count == 4)
        model.kinds = .views
        #expect(model.sections.isEmpty && model.selected == nil)
        #expect(model.schemas(of: one.id) == ["public"])
    }

    /// The words, the symbol and the pane beside the list follow one rule.
    @Test func onlyAResultWithoutDoubtIsCalledTheSame() throws {
        typealias Table = SchemaSnapshot.Object
        func result(_ source: [Table], _ target: [Table], _ settings: SchemaComparison.Settings = .init()) throws -> SchemaComparison {
            try SchemaComparison(source: ComparedShops.snapshot(source), target: ComparedShops.snapshot(target), settings: settings)
        }
        func looksClean(_ comparison: SchemaComparison) -> Bool {
            let isChecked = SchemaCompareText.symbol(of: comparison) == "checkmark.circle"
            let isSaid = SchemaCompareText.summary(of: comparison) == L("No differences. Tables and views compared: \(comparison.entries.count).")
            #expect(isChecked == comparison.isClean && isSaid == comparison.isClean)
            return comparison.isClean
        }
        let orders = ComparedShops.table("orders", [("id", "integer")])
        let (same, empty, less) = (try result([orders], [orders]), try result([], []), try result([orders], []))
        #expect(looksClean(same) && !looksClean(empty) && !looksClean(less))
        let hidden = ComparedShops.table("orders", [], unread: .refused("no"))
        let unread = try result([orders], [hidden])
        #expect(!looksClean(unread) && unread.doubts == [.notRead(1)])

        // A type of the other schema, which may be meant and may be not.
        let typed = ComparedShops.table("orders", [("state", "public.state")])
        let other = Table(
            key: SchemaObjectKey(database: "tenant", name: "orders", kind: "table"), definition: typed.definition, rules: typed.rules
        )
        let shared = try result([typed], [other], .init(sourceSchemas: ["public"], targetSchemas: ["tenant"]))
        #expect(shared.differences == 0 && shared.isComplete && !looksClean(shared))
        let lines = SchemaCompareText.doubts(of: shared, "Dev", "Staging")
        #expect(lines.count == 1 && lines.first?.contains("public.state (Dev)") == true)
    }

    /// The banner says it, and not only the list of what is never compared.
    @Test func whatADatabaseOrAnAccountLeavesOpenIsSaid() throws {
        func result(_ engine: SchemaSnapshot.Engine, _ one: CatalogFacts?, _ other: CatalogFacts?) throws -> SchemaComparison {
            func snapshot(_ facts: CatalogFacts?) -> SchemaSnapshot {
                SchemaSnapshot(
                    engine: engine, version: "1", readAt: Date(timeIntervalSince1970: 0), schemas: ["public"],
                    objects: [ComparedShops.table("orders", [("id", "integer")])], facts: facts
                )
            }
            return try SchemaComparison(source: snapshot(one), target: snapshot(other))
        }
        let whole = CatalogFacts(database: "a", collation: "C", seesEverything: true)
        let part = CatalogFacts(database: "b", collation: "C", seesEverything: false)
        let rights = try result(.mysql, whole, part)
        #expect(rights.differences == 0 && !rights.isClean)
        #expect(SchemaCompareText.symbol(of: rights) == "exclamationmark.triangle")
        #expect(SchemaCompareText.summary(of: rights) == L("No differences in what these accounts can see. Tables and views compared: \(1)."))
        let lines = SchemaCompareText.doubts(of: rights, "Dev", "Staging")
        #expect(lines.count == 1 && lines.first?.contains("“Staging”") == true)
        #expect(try SchemaCompareText.doubts(of: result(.mysql, nil, part), "Dev", "Staging").count == 2)

        let sorted = CatalogFacts(database: "b", collation: "en_US.UTF-8", seesEverything: true)
        let collations = try result(.postgres, whole, sorted)
        let told = SchemaCompareText.doubts(of: collations, "Dev", "Staging")
        #expect(!collations.isClean && told.count == 1 && told.first?.contains("en_US.UTF-8 (Staging)") == true)
        #expect(SchemaCompareText.summary(of: collations) == L("No differences in what could be compared."))
        #expect(try SchemaCompareText.doubts(of: result(.postgres, whole, nil), "Dev", "Staging").count == 1)
    }

    @Test func anAnswerAboutARenameIsWorkedOutWithoutReadingAgain() async throws {
        let shops = snapshots
        let reads = CallCount()
        let model = makeModel { _, _, _ in
            reads.count += 1
            return shops
        }
        model.compare()
        try await wait { model.phase == .done }
        func customers() -> SchemaComparison.Entry? { model.outcome?.comparison.entries.first { $0.id.name == "customers" } }
        let rename = try #require(customers()?.suggestions.first)
        model.answer(rename, isRename: true)
        try await wait { customers()?.outcome == .equal }
        #expect(model.confirmedRenames(of: try #require(customers())) == [rename])
        model.undo(rename)
        try await wait { customers()?.outcome == .different }
        model.answer(rename, isRename: false)
        try await wait { customers()?.suggestions == [] }
        #expect(reads.count == 1)
    }

    @Test func aSavedComparisonRemembersTheAnswersAndRunsAgain() async throws {
        let shops = snapshots
        let store = try BerryStore(path: ":memory:")
        for profile in [one, other] { try store.save(profile) }
        let storage = SchemaCompareModel.Storage(
            load: { try store.savedSchemaComparisons() }, save: { try store.save($0) }, delete: { try store.deleteSchemaComparison(id: $0) }
        )
        let model = makeModel(storage: storage) { _, _, _ in shops }
        model.target.schema = "public"
        model.save(as: "Release check")
        model.compare()
        try await wait { model.phase == .done }
        let rename = try #require(model.outcome?.comparison.entries.first { $0.id.name == "customers" }?.suggestions.first)
        model.answer(rename, isRename: true)
        model.setIgnored(.comments, true)
        #expect(model.storageFailure == nil)

        let later = makeModel(storage: storage) { _, _, _ in shops }
        await later.loadSaved()
        let saved = try #require(later.saved.first)
        #expect(later.saved.count == 1 && saved.name == "Release check")
        later.open(saved)
        try await wait { later.phase == .done }
        #expect(later.renames == [rename] && later.ignored == [.comments] && later.target.schema == "public")
        #expect(later.outcome?.comparison.entries.first { $0.id.name == "customers" }?.outcome == .equal)

        // Another choice is another comparison, and leaves the saved one.
        later.target.schema = nil
        later.compare()
        #expect(later.openSavedID == nil && later.renames.isEmpty)
        try await wait { later.phase == .done }
        #expect(try store.savedSchemaComparisons().map(\.settingsJSON) == [saved.settingsJSON])
        later.delete(saved)
        #expect(try store.savedSchemaComparisons().isEmpty && later.saved.isEmpty)
    }

    @Test func aSavedComparisonOfAnotherVersionIsNotRun() {
        let model = makeModel { _, _, _ in throw CancellationError() }
        model.open(SavedSchemaComparison(name: "old", sourceProfileID: one.id, targetProfileID: other.id, settingsJSON: "[]"))
        #expect(model.phase == .idle && model.storageFailure?.contains("old") == true)
    }

    @Test func aCancelledReadingLeavesNoResult() async throws {
        let asked = CallCount()
        let model = makeModel { _, _, _ in
            asked.count += 1
            try await Task.sleep(for: .seconds(600))
            throw DriverError.notConnected
        }
        model.compare()
        try await wait { asked.count == 1 }
        #expect(model.isRunning && !model.canCompare)
        model.cancel()
        #expect(model.phase == .idle && model.outcome == nil && model.canCompare)
    }

    /// What is ignored stands beside the result, so it has to be what the
    /// result was made with.
    @Test func aCancelledChangeOfADecisionIsTakenBack() async throws {
        let shops = snapshots
        let store = try BerryStore(path: ":memory:")
        for profile in [one, other] { try store.save(profile) }
        let storage = SchemaCompareModel.Storage(
            load: { try store.savedSchemaComparisons() }, save: { try store.save($0) }, delete: { try store.deleteSchemaComparison(id: $0) }
        )
        let model = makeModel(storage: storage) { _, _, _ in shops }
        model.save(as: "Release check")
        model.setIgnored(.collation, true)
        model.compare()
        try await wait { model.phase == .done }
        let kept = try store.savedSchemaComparisons().map(\.settingsJSON)
        let customers = model.outcome?.comparison.entries.first { $0.id.name == "customers" }
        let rename = try #require(customers?.suggestions.first)

        // No await until the end, so the new work cannot finish in between.
        model.setIgnored(.collation, false)
        model.answer(rename, isRename: true)
        #expect(model.ignored.isEmpty && model.outcome?.settings.ignored == [.collation])
        model.cancel()
        #expect(model.phase == .done)
        #expect(model.ignored == model.outcome?.settings.ignored && model.renames == model.outcome?.settings.renames)
        #expect(try store.savedSchemaComparisons().map(\.settingsJSON) == kept)
    }

    @Test func cancelReachesTheWorkOfTheComparison() async throws {
        let shops = snapshots
        let model = makeModel { _, _, _ in shops }
        model.compare()
        try await wait { model.phase == .done }
        #expect(model.comparing == nil)
        model.setIgnored(.collation, true)
        try await wait { model.comparing != nil || model.phase == .done }
        // It can have ended already on a fast machine.
        if let work = model.comparing {
            model.cancel()
            #expect(work.isCancelled)
        }
    }

    @Test func aResultWithOnlyGapsOpensOnThem() async throws {
        let orders = ComparedShops.table("orders", [("id", "integer")])
        let hidden = ComparedShops.table("orders", [], unread: .refused("no"))
        let whole = ComparedShops.snapshot([orders]), open = ComparedShops.snapshot([hidden]), empty = ComparedShops.snapshot([])
        let reads = CallCount()
        let model = makeModel { _, _, _ in
            reads.count += 1
            return (source: whole, target: reads.count == 1 ? open : empty)
        }
        model.compare()
        try await wait { model.phase == .done }
        #expect(model.filter == .notCompared && model.selectedID?.name == "orders")
        // The next one has a difference, which must not be hidden by that.
        model.compare()
        try await wait { model.phase == .done }
        #expect(model.filter == .differences && model.sections.map(\.outcome) == [.onlyInSource])
    }

    @Test func aFailureNamesItsSide() async throws {
        let model = makeModel { _, _, _ in throw SchemaSidesReader.SideFailure(side: .target, error: DriverError.connectionLost("reset by peer")) }
        model.compare()
        try await wait { !model.isRunning }
        guard case let .failed(reason) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(reason.contains("“Staging”") && !reason.contains("“Dev”"))
        let engines = SchemaCompareText.failure(SchemaComparison.Failure.differentEngines(.mysql, .mariadb), "Dev", "Staging")
        #expect(engines.contains("MySQL") && engines.contains("MariaDB"))
    }

    /// The person reads what to do where the comparison cannot ask.
    @Test func aMissingPasswordSaysHowToGoOn() {
        let needed = SSHSecretNeeded(kind: .password, wasWrong: false, server: "ops@edge:22", message: "SSH: missing password")
        let hint = "Open this connection in a window and keep it open, then compare again."
        func text(_ error: any Error) -> String {
            SchemaCompareText.failure(SchemaSidesReader.SideFailure(side: .source, error: error), "Dev", "Staging")
        }
        let said = text(needed)
        #expect(said.contains("“Dev”") && said.hasSuffix(hint))
        #expect(!text(DriverError.connectionFailed("refused")).contains(hint))
    }

    /// The picker does not offer such a pair. A saved comparison can hold one
    /// after a connection was changed.
    @Test func twoEnginesAreRefusedBeforeAnythingIsOpened() {
        let lite = ComparedShops.profile("File", driver: "sqlite")
        let reads = CallCount()
        let model = makeModel([one, lite]) { _, _, _ in
            reads.count += 1
            throw CancellationError()
        }
        model.compare()
        guard case let .failed(reason) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(reason.contains("PostgreSQL") && reason.contains("SQLite") && reads.count == 0)
    }

    @Test func onlyConnectionsOfOneEngineAreOffered() {
        let lite = ComparedShops.profile("File", driver: "sqlite"), remote = ComparedShops.profile("Edge", driver: "libsql")
        let cache = ComparedShops.profile("Cache", driver: "redis")
        let model = makeModel([one, other, lite, remote, cache]) { _, _, _ in throw CancellationError() }
        #expect(model.target.profileID == cache.id)
        #expect(model.connections().map(\.name) == ["Dev", "Staging", "File", "Edge"])
        #expect(model.connections(beside: model.source).map(\.name) == ["Dev", "Staging"])
        model.choose(other.id, for: .target)
        model.choose(lite.id, for: .source)
        #expect(model.target.profileID == nil && !model.canCompare)
        #expect(model.connections(beside: model.source).map(\.name) == ["File", "Edge"])
    }

    /// Two connections of one name have to look different in the pickers and
    /// in the result, by the first thing that tells them apart.
    @Test func connectionsOfOneNameAreToldApart() async throws {
        let shop = ComparedShops.profile("Shop", host: "db1", port: 5432)
        let moved = ComparedShops.profile("shop", host: "db2", port: 5432)
        let tested = ComparedShops.profile("Shop", host: "db1", port: 5433)
        let archive = ComparedShops.profile("Shop", host: "db1", port: 5432, database: "archive")
        let shops = snapshots
        #expect(makeModel([shop, other]) { _, _, _ in shops }.label(of: shop) == "Shop")
        #expect(makeModel([shop, moved]) { _, _, _ in shops }.label(of: shop) == "Shop (db1)")
        #expect(makeModel([shop, tested, moved]) { _, _, _ in shops }.label(of: shop) == "Shop (db1:5432)")
        let model = makeModel([shop, archive]) { _, _, _ in shops }
        #expect(model.label(of: shop) == "Shop (db1:5432/shop)" && model.label(of: archive) == "Shop (db1:5432/archive)")
        model.target.schema = "public"
        model.compare()
        try await wait { model.phase == .done }
        let outcome = try #require(model.outcome)
        #expect(outcome.name(.source) == "Shop (db1:5432/shop)" && outcome.name(.target) == "Shop (db1:5432/archive) · public")
        #expect(outcome.fullName(.target) == "Shop (db1:5432/archive) · archive · public")
    }

    @Test func theDatabaseThatIsReadIsNamed() {
        func named(_ name: String) -> String { L("Database: \(name)") }
        func names(_ profile: ConnectionProfile, _ schema: String? = nil) -> [String] {
            [SchemaCompareText.fullName(profile.name, of: profile, schema: schema), SchemaCompareText.database(of: profile, schema: schema)]
        }
        #expect(names(one, "public") == ["Dev · shop · public", named("shop")])
        let bare = ComparedShops.profile("Dev", database: nil)
        #expect(names(bare) == ["Dev · \(L("default database"))", L("This connection names no database, so the default one of its account is read.")])
        let read = SchemaCompareText.fullName(bare.name, of: bare, schema: nil, current: "postgres")
        #expect(read == "Dev · postgres")
        // There the schema is the database.
        let mysql = ComparedShops.profile("Dev", driver: "mysql"), all = ComparedShops.profile("Dev", driver: "mysql", database: "")
        #expect(names(mysql) == ["Dev · shop", named("shop")])
        #expect(names(mysql, "other") == ["Dev · other", named("other")])
        #expect(names(all) == ["Dev · \(L("all databases"))", L("This connection names no database, so all of them are read.")])
        let file = ConnectionProfile(driverID: "sqlite", name: "File", filePath: "/data/shop.sqlite")
        #expect(names(file) == ["File · shop.sqlite", named("shop.sqlite")])

        let model = makeModel { _, _, _ in throw CancellationError() }
        #expect(model.database(of: .source) == named("shop"))
        model.choose(nil, for: .target)
        #expect(model.database(of: .target) == nil)
    }

    @Test func theSameDatabaseTwiceIsPointedOut() {
        let twin = ComparedShops.profile("Dev again", host: "DEV")
        let model = makeModel([one, twin]) { _, _, _ in throw CancellationError() }
        #expect(model.isSameTwice)
        model.source.schema = "a"
        #expect(model.isSameTwice)
        model.target.schema = "b"
        #expect(!model.isSameTwice)
        model.target.schema = "a"
        #expect(model.isSameTwice)
    }

    @Test func aDefinitionIsWrittenALineForEachPart() {
        var index = TableRules.Index(name: "orders_total", method: "btree", isUnique: false, parts: [.init("total", options: "DESC")])
        index.filter = "(total > 0)"
        let orders = ComparedShops.table("orders", [("id", "integer"), ("total", "numeric")], rules: TableRules(
            constraints: [.init(name: "orders_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")], indexes: [index]
        ))
        #expect(SchemaCompareText.definition(of: orders, showsNames: true) == """
            id integer NOT NULL
            total numeric NOT NULL

            CONSTRAINT orders_pkey PRIMARY KEY (id)
            INDEX orders_total (total DESC) USING btree WHERE (total > 0)
            """)
        #expect(!SchemaCompareText.definition(of: orders, showsNames: false).contains("orders_"))
        let key = ForeignKeyConstraint(
            source: TableRef(name: "orders"), target: TableRef(database: "shop", name: "customers"), name: "orders_customer", ordinal: 0,
            pairs: [.init(column: "customer_id", referencedColumn: "id")], onDelete: .cascade, isEnforced: true, isValidated: false
        )
        let referring = ComparedShops.table("orders", [("customer_id", "integer")], rules: TableRules(foreignKeys: [.init(key)]))
        #expect(SchemaCompareText.definition(of: referring, showsNames: true)
            .hasSuffix("\nFOREIGN KEY orders_customer (customer_id) → shop.customers (id) ON DELETE CASCADE NOT VALID"))
        index.isValid = false
        let unused = ComparedShops.table("orders", [("total", "numeric")], rules: TableRules(indexes: [index]))
        #expect(SchemaCompareText.definition(of: unused, showsNames: true).hasSuffix("WHERE (total > 0) NOT USED"))
        index.properties = ["NULLS NOT DISTINCT"]
        let distinct = ComparedShops.table("orders", [("total", "numeric")], rules: TableRules(indexes: [index]))
        #expect(SchemaCompareText.definition(of: distinct, showsNames: true).hasSuffix("WHERE (total > 0) NULLS NOT DISTINCT NOT USED"))
        // One the server chose is left out of the comparison.
        index.name = ""
        let unnamed = ComparedShops.table("orders", [("total", "numeric")], rules: TableRules(indexes: [index]))
        #expect(SchemaCompareText.definition(of: unnamed, showsNames: true).contains("\nINDEX (total DESC)"))
        var strict = TableRules()
        strict.options = ["STRICT", "WITHOUT ROWID"]
        let declared = ComparedShops.table("orders", [("total", "numeric")], rules: strict)
        #expect(SchemaCompareText.definition(of: declared, showsNames: true) == "total numeric NOT NULL\n\nOPTIONS STRICT, WITHOUT ROWID")
    }

    @Test func theStateOfACheckIsSaidOnce() {
        func line(_ definition: String, isEnforced: Bool?, isValidated: Bool?) -> String {
            var check = TableRules.Constraint(name: "positive", kind: .check, definition: definition)
            (check.isEnforced, check.isValidated) = (isEnforced, isValidated)
            let orders = ComparedShops.table("orders", [("total", "numeric")], rules: TableRules(constraints: [check]))
            return SchemaCompareText.definition(of: orders, showsNames: true).components(separatedBy: "\n").last ?? ""
        }
        // PostgreSQL has it in the definition.
        #expect(line("CHECK ((total > 0)) NOT VALID", isEnforced: true, isValidated: false)
            == "CONSTRAINT positive CHECK ((total > 0)) NOT VALID")
        #expect(line("CHECK ((total > 0)) NOT ENFORCED", isEnforced: false, isValidated: false)
            == "CONSTRAINT positive CHECK ((total > 0)) NOT ENFORCED")
        #expect(line("CHECK ((total > 0))", isEnforced: true, isValidated: true) == "CONSTRAINT positive CHECK ((total > 0))")
        // MySQL and SQL Server give the condition alone.
        #expect(line("(`total` > 0)", isEnforced: false, isValidated: nil) == "CONSTRAINT positive CHECK (`total` > 0) NOT ENFORCED")
        #expect(line("([total]>(0))", isEnforced: true, isValidated: false) == "CONSTRAINT positive CHECK ([total]>(0)) NOT VALID")
    }

    /// `equatable()` would keep the old marks otherwise.
    @Test func theMarksOfTwoTextsArePartOfTheirView() {
        let inTime = TextComparisonView(before: "a", after: "b")
        #expect(inTime == TextComparisonView(before: "a", after: "b"))
        #expect(inTime != TextComparisonView(before: "a", after: "b", marksAlike: true))
    }

    /// What is never looked at is said for each engine.
    @Test func theLimitsNameWhatEachEngineLeavesOut() {
        func text(_ engine: SchemaSnapshot.Engine) -> String { SchemaCompareText.limits(of: engine).joined(separator: "\n") }
        #expect(text(.postgres).contains("MATCH FULL") && text(.mariadb).contains("system versioning"))
        #expect(text(.sqlserver).contains("NOT FOR REPLICATION"))
        let named: [(SchemaSnapshot.Engine, [String])] = [
            (.postgres, ["identity", "rule"]), (.mysql, ["SRID", "parser", "Orders"]), (.mariadb, ["SRID", "collation", "Orders"]),
            (.sqlserver, ["XML schema collection", "FILESTREAM", "sp_bindrule", "ledger"]), (.sqlite, ["ON CONFLICT"]),
        ]
        for (engine, words) in named {
            for word in words { #expect(text(engine).contains(word), "\(engine) \(word)") }
        }
        // These two are compared.
        #expect(!text(.postgres).contains("NULLS NOT DISTINCT") && !text(.sqlserver).contains("IGNORE_DUP_KEY"))
        let guessed = L("Names of constraints and indexes that the server chose are not compared. Names that look numbered by the server are taken for such.")
        #expect(text(.mysql).contains(guessed) && !text(.sqlserver).contains(guessed) && !text(.postgres).contains(guessed))
    }

    @Test func theToolOpensOnceAndStopsWithItsTab() throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        vm.openTool(.compareSchemas)
        let model = try #require(vm.schemaCompare)
        vm.openTool(.compareSchemas)
        #expect(vm.schemaCompare === model && vm.tabs.count == 1)
        vm.closeTab(id: "tool:compareSchemas")
        #expect(vm.schemaCompare == nil)
    }
}
