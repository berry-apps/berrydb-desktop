import AppKit
import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Testing

@testable import BerryCore
@testable import BerryDiagram
@testable import BerryUI

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

@MainActor
@Suite("Likely relationships on a diagram tab")
struct DiagramLikelyTests {
    private typealias Server = DiagramServer

    /// What the save panel would answer.
    @MainActor private final class Choice {
        var includesLikely = true
        var format = DiagramFileFormat.mermaid
    }

    private static let schema = DiagramSubject.schema("public", name: "public", catalog: nil)
    private static func side(_ table: String, _ column: String) -> DiagramJoin.Side {
        .init(table: TableRef(database: "public", name: table), column: column)
    }
    private static let joins: [Set<DiagramJoin>: [Int]] = [
        [DiagramJoin(side("order_items", "order_id"), side("orders", "id"))]: Array(0..<14),
    ]

    /// The shop without any key.
    private func open(
        _ server: Server = Server(tables: Server.shopTables, keys: []), joins: [Set<DiagramJoin>: [Int]]? = joins,
        exporter: DiagramExporter = DiagramExporter()
    ) async throws -> DiagramTabState {
        let loader = DiagramLoader(Self.schema, session: server.session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600)))
        let state = DiagramTabState(
            loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName(), exporter: exporter,
            joinReader: { Server.joinReader(joins) }
        )
        state.load()
        try await Server.wait { state.canChange }
        return state
    }

    private func switchLikely(_ state: DiagramTabState) async throws {
        let isShown = state.showsLikely
        state.toggleLikely()
        try await Server.wait { state.showsLikely != isShown && state.canChange }
    }

    private func pairs(_ state: DiagramTabState) -> Set<String> {
        Set((state.reading?.model.guesses ?? []).map { DiagramText.columns(of: $0, in: DiagramModel(tables: [], relationships: [])) })
    }

    @Test func theSwitchShowsThemAndAsksTheServerForNothing() async throws {
        let server = Server(tables: Server.shopTables, keys: [])
        let state = try await open(server)
        #expect(!state.showsLikely && state.reading?.model.lines.isEmpty == true)
        let calls = server.calls
        try await switchLikely(state)
        #expect(pairs(state) == [
            "addresses.customer_id → customers.id", "orders.customer_id → customers.id",
            "orders.address_id → addresses.id", "order_items.order_id → orders.id",
            "order_items.product_id → products.id",
        ])
        #expect(state.reading?.model.relationships.isEmpty == true)
        #expect(server.calls == calls)
        try await switchLikely(state)
        #expect(state.reading?.model.lines.isEmpty == true && state.reading?.likely == nil)
    }

    /// Changes that are made while the history is read wait for one reading.
    @Test func theHistoryIsReadOnceForChangesInARow() async throws {
        let (reads, joins) = (LockedCount(), Self.joins)
        let loader = DiagramLoader(
            Self.schema, session: Server(tables: Server.shopTables, keys: []).session(), reader: DiagramReader(connections: Server.connections(), limit: .seconds(600))
        )
        let state = DiagramTabState(loader: loader, database: "shop", driver: .postgres, pasteboard: .withUniqueName(), joinReader: {
            {
                reads.add()
                return joins
            }
        })
        state.load()
        try await Server.wait { state.canChange }
        try await switchLikely(state)
        let (before, reading) = (reads.value, try #require(state.reading))
        state.joins = nil
        async let first = state.checked(reading)
        async let second = state.checked(reading)
        #expect(await [first, second].allSatisfy { $0?.model.guesses.count == 5 })
        #expect(reads.value == before + 1)
    }

    @Test func aLineSaysWhyItIsLikely() async throws {
        let state = try await open()
        try await switchLikely(state)
        let model = try #require(state.drawing?.model)
        let guess = try #require(model.guesses.first { $0.constraint.source.name == "order_items" && $0.constraint.target.name == "orders" })
        #expect(DiagramText.note(for: .keys([guess.id]), in: model) == DiagramNote(title: "order_items.order_id → orders.id", sentences: [
            "Likely relationship. No foreign key declares it.", "Name and type match the primary key of orders.", "Joined in 14 queries in history.",
        ]))
        #expect(DiagramText.description(of: guess, in: model)
            == "likely relationship, order_items.order_id may refer to orders.id, Name and type match the primary key of orders, Joined in 14 queries in history")
        let orders = try #require(model.tables.first { $0.ref.name == "orders" })
        #expect(DiagramText.description(of: orders, in: model).hasSuffix("0 relationships, 3 likely relationships"))
    }

    @Test func aWrongOneStaysHiddenOnTheDiagram() async throws {
        let state = try await open()
        try await switchLikely(state)
        let guess = try #require(state.reading?.model.guesses.first { $0.constraint.target.name == "addresses" })
        let scroll = DiagramScrollView()
        scroll.show(try #require(state.drawing), restoring: nil)
        scroll.canvas.onHideLikely = { state.hideLikely($0) }
        let item = try #require(scroll.canvas.menu(for: .keys([guess.id])).items.first { $0.title == L("Hide on This Diagram") })
        _ = item.target?.perform(item.action)
        try await Server.wait { state.reading?.likely?.hiddenCount == 1 && state.canChange }
        #expect(state.reading?.model.guesses.count == 4)

        let id = state.drawing?.id
        state.load()
        try await Server.wait { state.drawing?.id != id && state.canChange }
        #expect(state.reading?.model.guesses.count == 4 && state.reading?.model.guesses.contains { $0.id == guess.id } == false)
        state.showHiddenLikely()
        try await Server.wait { state.reading?.model.guesses.count == 5 }
    }

    @Test func theCheckSaysWhatItWentByAndWhenItFoundNothing() async throws {
        func text(_ state: DiagramTabState) throws -> String? {
            DiagramText.notice(for: try #require(state.reading), of: "public", on: .postgres)
        }
        let state = try await open(joins: nil)
        try await switchLikely(state)
        #expect(try text(state) == "5 likely relationships. No foreign key declares them. "
            + "Names and types were checked. Joins were not, because queries of this connection are not logged.")
        let declared = try await open(.shop())
        try await switchLikely(declared)
        #expect(try text(declared)
            == "No likely relationships were found. Names, types and the joins in the query history were checked.")
    }

    @Test func aFileMarksThemOrLeavesThemOut() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramLikelyTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try #require(UserDefaults(suiteName: folder.lastPathComponent))
        defer { defaults.removePersistentDomain(forName: folder.lastPathComponent) }
        let choice = Choice()
        let exporter = DiagramExporter(defaults: defaults) { options, name in
            (options.includesLikely, options.format) = (choice.includesLikely, choice.format)
            return folder.appendingPathComponent("\(name).\(choice.format.fileExtension)")
        }
        let state = try await open(exporter: exporter)
        try await switchLikely(state)
        func file() async throws -> String {
            state.export()
            try await Server.wait { state.canExport }
            #expect(state.exporter.notice == nil)
            return try String(contentsOf: folder.appendingPathComponent("public.\(choice.format.fileExtension)"), encoding: .utf8)
        }
        #expect(try await file().contains("(likely, no foreign key)"))
        choice.format = .svg
        let caption = "Dashed lines: likely relationships that no foreign key declares"
        #expect(try await file().contains(caption))
        choice.includesLikely = false
        #expect(try await !file().contains(caption))
        choice.format = .mermaid
        let plain = try await file()
        #expect(!plain.contains("likely") && !plain.contains(".."))
    }

    /// The copied, printed and dragged picture is one, and the texts say it
    /// in their own way.
    @Test func whatIsCopiedAndPrintedMarksThem() async throws {
        let state = try await open()
        try await switchLikely(state)
        let svg = try #require(state.drawing?.picture.svg())
        #expect(svg.contains("Dashed lines: likely relationships that no foreign key declares"))
        for (format, mark) in [(DiagramCopyFormat.mermaid, "(likely, no foreign key)"), (.dbml, "// Likely, and not declared as a foreign key")] {
            state.pasteboard.clearContents()
            state.copy(as: format)
            try await Server.wait { state.pasteboard.string(forType: .string) != nil }
            let text = try #require(state.pasteboard.string(forType: .string))
            #expect(text.components(separatedBy: mark).count == 6)
            #expect(!text.contains("Ref") && !text.contains(" FK"))
        }
    }

    /// A workspace on the sample database, whose folder is removed after.
    private func withSampleDatabase(_ check: @MainActor (WorkspaceViewModel) async throws -> Void) async throws {
        DriverRegistry.register(SQLiteDriver.self)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramLikelyTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        await vm.openSampleDatabase(dataDirectory: folder)
        defer { vm.disconnect() }
        try await check(vm)
    }

    @Test func aStatementCountsOnceHoweverOftenItRan() async throws {
        try await withSampleDatabase { vm in
            let objects = vm.objects
            func side(_ name: String, _ column: String) throws -> DiagramJoin.Side {
                .init(table: try #require(objects.first { $0.name == name }).ref, column: column)
            }
            let join: Set = [DiagramJoin(try side("order_items", "order_id"), try side("orders", "id"))]
            let session = try #require(vm.session), store = try #require(vm.store)
            let read = try #require(vm.joinReader(for: session))
            let before = read()[join]?.count ?? 0
            let sql = "SELECT 'once' FROM orders o JOIN order_items i ON i.order_id = o.id"
            for (text, status) in [(sql, "success"), (sql, "success"), (sql + " WHERE o.id = 1", "success"), (sql + " WHERE", "failed")] {
                try store.record(QueryHistoryEntry(profileID: session.profileID, sql: text, startedAt: Date(), durationMS: 1, status: status))
            }
            #expect(read()[join]?.count == before + 2)
        }
    }

    @Test func aConnectionThatLogsNothingHasNoHistory() async throws {
        try await withSampleDatabase(checkLogging)
    }

    private func checkLogging(_ vm: WorkspaceViewModel) async throws {
        let table = try #require(vm.objects.first { $0.name == "orders" })
        vm.openDiagram(try #require(vm.diagramSchema(of: table)))
        guard case .diagram(let state)? = vm.activeTab else { throw DriverError.notConnected }
        try await Server.wait { state.canChange }
        try await switchLikely(state)
        #expect(state.reading?.likely?.usesHistory == true)
        try await switchLikely(state)

        var profile = try #require(vm.profiles.first { $0.id == vm.activeProfileID })
        profile.historyEnabled = false
        vm.save(profile: profile, secrets: ConnectionSecrets())
        try await switchLikely(state)
        #expect(state.reading?.likely?.usesHistory == false)
    }
}
