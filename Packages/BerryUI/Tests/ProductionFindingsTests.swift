import BerryAI
import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryUI

/// A production database is read once, when a person asks for it, and nothing
/// of that is stored. `DriverRegistry` is shared, so these run one after
/// another.
@MainActor
@Suite("Findings of a production database", .serialized)
struct ProductionFindingsTests {
    private struct Shop {
        let vm: WorkspaceViewModel
        let profileID: UUID
        let file: URL

        @MainActor var model: FindingsModel { vm.findingsModel }

        /// What the screen does when it opens, and each time its key moves.
        @MainActor func openScreen() async {
            await vm.reloadSchemaStatus()
            await model.load { try await vm.findings(isWhole: $0) }
            await model.loadQueries { await vm.recentQueryInsights() }
            vm.toolScreens.insights = model.forAssistant
        }

        @MainActor func table(_ name: String) throws -> SchemaObject { try #require(vm.objects.first { $0.name == name }) }
    }

    /// `logs` has no key, and `customers` has nothing to say about.
    private func withShop(_ body: (Shop) async throws -> Void) async throws {
        let file = try ComparedShops.makeFile()
        defer { try? FileManager.default.removeItem(at: file) }
        for statement in ["CREATE TABLE customers (id INTEGER PRIMARY KEY)", "CREATE TABLE logs (msg TEXT)", "INSERT INTO logs VALUES ('zqrow')"] {
            try await ComparedShops.run(statement, on: file)
        }
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let profile = ConnectionProfile(driverID: "sqlite", name: "Shop", envColor: "production", filePath: file.path)
        vm.save(profile: profile, secrets: ConnectionSecrets())
        await vm.connect(profile: profile)
        try #require(vm.session?.isProduction == true && vm.canCheckOnce)
        let shop = Shop(vm: vm, profileID: profile.id, file: file)
        do {
            try await body(shop)
        } catch {
            vm.disconnect()
            throw error
        }
        vm.disconnect()
    }

    // MARK: What is sent

    @Test func openingTheScreenOnProductionSendsNothing() async throws {
        try await withShop { shop in
            let vm = shop.vm, heard = Heard(), logs = try shop.table("logs")
            try await StatementText.$listener.withValue({ heard.add($0) }) {
                await shop.openScreen()
                await vm.countFindings(about: logs)
                #expect(shop.model.hasLoaded && shop.model.report == nil && vm.openFindings(about: logs) == nil)
                #expect(vm.toolScreens.insights?.isEmpty == true)
                #expect(vm.productionOffer != nil && !vm.productionCheck.hasResult)
                #expect(heard.texts.isEmpty, "\(heard.texts)")

                // The same ears hear the check itself.
                try await vm.checkOnce()
                let sent = heard.texts.count
                #expect(sent > 0)
                // What it found is shown without another statement.
                await shop.openScreen()
                await vm.countFindings(about: logs)
                #expect(shop.model.report?.items.map(\.finding.table.name) == ["logs"])
                #expect(heard.texts.count == sent)
            }
        }
    }

    @Test func checkOnceSendsReadsAlone() async throws {
        try await withShop { shop in
            let heard = Heard(), before = try Data(contentsOf: shop.file)
            let report = try await StatementText.$listener.withValue({ heard.add($0) }) { try await shop.vm.checkOnce() }
            #expect(report.isOneReading && report.ran.contains(.noPrimaryKey))
            let writing: Set = [
                "INSERT", "UPDATE", "DELETE", "REPLACE", "CREATE", "ALTER", "DROP", "ANALYZE", "VACUUM", "REINDEX", "ATTACH",
            ]
            #expect(!heard.texts.isEmpty)
            for sql in heard.texts {
                let first = sql.split { !$0.isLetter }.first.map { $0.uppercased() } ?? ""
                #expect(!writing.contains(first), "\(sql)")
                // The catalog names the table, and nothing reads its rows.
                #expect(sql.range(of: #"FROM\s+["`\[]?logs"#, options: [.regularExpression, .caseInsensitive]) == nil, "\(sql)")
            }
            #expect(try Data(contentsOf: shop.file) == before)
        }
    }

    @Test func withoutALicenceNothingIsChecked() async throws {
        try await withShop { shop in
            shop.vm.intelligenceEntitled = false
            let heard = Heard()
            #expect(shop.vm.productionOffer == nil)
            await StatementText.$listener.withValue({ heard.add($0) }) {
                await #expect(throws: CancellationError.self) { try await shop.vm.checkOnce() }
            }
            #expect(heard.texts.isEmpty)
        }
    }

    /// The one reading stays, and the numbers of the rows come from the store.
    @Test func whatIsCountedLaterIsShownWithoutAnotherReading() async throws {
        try await withShop { shop in
            let vm = shop.vm, session = try #require(vm.session), heard = Heard(), table = TableRef(name: "logs")
            let columns = try await session.connection.introspector.tableDetail(table).columns
            try await vm.checkOnce()
            await shop.openScreen()
            let readAt = shop.model.report?.schemaReadAt, revision = vm.productionCheck.revision
            #expect(shop.model.report?.items.map(\.finding.check) == [.noPrimaryKey])

            let evidence = Evidence(count: .exact, source: .query, readAt: FoundThings.day, rowsRead: 1)
            let number = ReadingResult.Number(measure: .filled("msg"), value: 0, evidence: evidence)
            guard let keep = vm.readingWork(for: TableReading(table: table, measures: [number.measure])).keep else {
                Issue.record("nothing is kept")
                return
            }
            let isKept = await keep(ReadingResult(numbers: [number], rowsRead: 1, isOver: true), columns)
            #expect(isKept)
            await StatementText.$listener.withValue({ heard.add($0) }) { await shop.openScreen() }
            #expect(shop.model.report?.items.contains { $0.finding.check == .columnAlwaysEmpty } == true)
            #expect(shop.model.report?.schemaReadAt == readAt && vm.productionCheck.revision == revision)
            #expect(heard.texts.isEmpty, "\(heard.texts)")
        }
    }

    // MARK: What is kept

    private func expectNothingStored(_ shop: Shop, _ when: String) throws {
        let store = try #require(shop.vm.store), id = shop.profileID
        let state = try store.schemaGraphState(profileID: id)
        #expect(state?.lastCheckedAt == nil, "\(when)")
        #expect(try store.schemaStats(profileID: id).isEmpty && store.statisticsGaps(profileID: id) == nil, "\(when)")
        #expect(shop.vm.schemaStatus.objectCount == 0 && !shop.vm.schemaStatus.hasCopy, "\(when)")
    }

    @Test func checkOnceStoresNothing() async throws {
        try await withShop { shop in
            let vm = shop.vm
            // One that is stopped before it gave anything.
            vm.productionCheck.start()
            let stopped = try #require(vm.productionCheck.task)
            vm.productionCheck.stop()
            await stopped.value
            #expect(!vm.productionCheck.isReading && !vm.productionCheck.hasResult && vm.productionCheck.failure == nil)
            await vm.reloadSchemaStatus()
            try expectNothingStored(shop, "stopped")

            try await vm.checkOnce()
            #expect(vm.productionCheck.hasResult)
            await vm.reloadSchemaStatus()
            try expectNothingStored(shop, "checked")

            // One that fails keeps what the one before gave.
            try FileManager.default.removeItem(at: shop.file)
            await #expect(throws: (any Error).self) { try await vm.checkOnce() }
            #expect(vm.productionCheck.failure != nil && vm.productionCheck.hasResult && !vm.productionCheck.isReading)
            await vm.reloadSchemaStatus()
            try expectNothingStored(shop, "failed")

            vm.disconnect()
            #expect(!vm.productionCheck.hasResult && vm.tableFindings == nil)
            #expect(try await vm.findings() == nil)
        }
    }

    // MARK: The page of a table

    @Test func tableWithoutFindingsHasNoLine() async throws {
        try await withShop { shop in
            let vm = shop.vm, logs = try shop.table("logs"), customers = try shop.table("customers")
            try await vm.checkOnce()
            await vm.countFindings(about: logs)
            #expect(vm.openFindings(about: logs) == 1)
            #expect(vm.openFindings(about: customers) == nil)

            vm.showFindings(about: logs)
            #expect(vm.activeTabID == WorkspaceTab.tool(.insights).id && vm.findingsModel.search == "logs")
        }
    }

    // MARK: The assistant

    /// The tool can be used at any time, so on production it gets nothing.
    /// What a person asks about the screen has what was found.
    @Test func onlyAQuestionGivesWhatWasFound() async throws {
        try await withShop { shop in
            let vm = shop.vm
            try await vm.checkOnce()
            await shop.openScreen()
            vm.openTool(.insights)
            let read = try #require(vm.read(TabRequest(), TabAccess(givesRows: true, keepsOwnText: true)))
            #expect(!read.facts.contains("logs") && read.facts.contains("They are not given here."))
            #expect(vm.toolScreens.insights?.findings.map(\.table.name) == ["logs"])
        }
    }

    // MARK: One reading after another

    private static func checked() throws -> CheckedSchema { try CheckedSchema.once(ComparedShops.snapshot([]), StatsReading(), dialect: nil) }

    @Test func whatComesAfterAStopIsDropped() throws {
        let check = ProductionCheck(), session = UUID()
        let first = try check.begin().number
        check.note(.init(done: 3, total: 9), of: first)
        check.note(.init(done: 2, total: 9), of: first)
        #expect(check.isReading && check.progress?.done == 3)
        check.stop()
        #expect(try !check.keep(Self.checked(), of: session, number: first, counts: 0))
        check.end(first, with: DriverError.notConnected)
        #expect(!check.isReading && !check.hasResult && check.failure == nil && check.checked(of: session) == nil)

        let second = try check.begin().number, revision = check.revision
        #expect(try check.keep(Self.checked(), of: session, number: second, counts: 0))
        #expect(check.hasResult && check.revision > revision && check.checked(of: session) != nil && check.checked(of: UUID()) == nil)
        check.forget()
        #expect(!check.hasResult && check.checked(of: session) == nil)
    }

    @Test func aVeryLargeDatabaseAsksForItsSchemas() throws {
        let check = ProductionCheck()
        let first = try check.begin()
        #expect(first.schemas == nil)
        check.end(first.number, with: SchemaSnapshotReader.TooMany(schemas: [.init(name: "a", count: 15_000), .init(name: "b", count: 9_000)]))
        #expect(check.isChoosing && check.offered.map(\.name) == ["a", "b"] && !check.canStart && check.failure == nil)
        #expect(throws: SchemaSnapshotReader.TooMany.self) { try check.begin() }
        check.chosen = ["b"]
        #expect(check.canStart)
        let second = try check.begin()
        #expect(second.schemas == ["b"] && !check.isChoosing)
        #expect(try check.keep(Self.checked(), of: UUID(), number: second.number, counts: 0))
        // Asked again, it offers the choice before anything is read.
        check.start()
        #expect(check.isChoosing && !check.isReading && check.task == nil)
        check.stopChoosing()
        #expect(!check.isChoosing && check.hasResult)
    }

    /// A reading that is refused before it begins leaves no endless progress.
    @Test func aRefusedReadingEnds() async throws {
        let check = ProductionCheck { throw CancellationError() }
        check.start()
        #expect(check.isReading)
        await check.task?.value
        #expect(!check.isReading && check.canStart)
    }

    // MARK: Words

    /// Where no read-only mode protects the database, the statements are named.
    @Test func theScreenSaysWhatIsSent() {
        for driver in [DriverID.postgres, .mysql, .sqlite] {
            #expect(said(driver).contains(L("It uses a connection of its own, in read-only mode.")))
        }
        #expect(said(.sqlserver).contains { $0.contains("SELECT") && $0.contains("SET") })
        #expect(said(.libsql).contains { $0.contains("SELECT") && $0.contains("PRAGMA") })
        #expect(said(.postgres)[0] != said(.sqlite)[0])
    }

    /// How long it takes depends on the server, and a statement that runs may
    /// go on there after a stop.
    @Test func theScreenPromisesNoTime() {
        for driver in [DriverID.postgres, .mysql, .sqlserver, .sqlite, .libsql] {
            let lines = said(driver)
            #expect(lines.contains { $0.contains("After “Stop” no further group is read.") })
            for word in ["minute", "second", "fast", "quick", "at any time"] {
                let using = lines.filter { $0.localizedCaseInsensitiveContains(word) }
                #expect(using.isEmpty, "\(word)")
            }
        }
    }

    private func said(_ driver: DriverID) -> [String] { ProductionCheckText.about(driver).map(\.text) }
}
