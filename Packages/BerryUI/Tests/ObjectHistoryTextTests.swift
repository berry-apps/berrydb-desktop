import BerryDriverKit
import BerryDriverPostgres
import BerryDriverTestKit
import BerryGraph
import Foundation
import GRDB
import Testing

@testable import BerryCore
@testable import BerryStore
@testable import BerryUI

@Suite("Words for how a table has changed")
struct ObjectHistoryTextTests {
    private let british = Locale(identifier: "en_GB")
    /// 28 December 2026, in the middle of the day of the Mac.
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 12)) ?? .distantPast

    /// A reading `days` days before now.
    private func reading(_ days: Int, rows: Int64? = nil, size: Int64? = nil) -> SchemaStatsDay {
        SchemaStatsDay(
            day: 0, readAt: Calendar.current.date(byAdding: .day, value: -days, to: now) ?? now, rows: rows, sizeBytes: size
        )
    }

    private func change(from before: SchemaStatsDay, to after: SchemaStatsDay, on driver: DriverID = .postgres) -> String? {
        ObjectText.change(of: after, since: before, on: driver, now: now, locale: british)?.words
    }

    private func fact(_ history: ObjectHistory, on driver: DriverID = .postgres) -> ObjectFact? {
        ObjectText.change(in: history, on: driver, now: now, locale: british)
    }

    // MARK: Two readings

    @Test func theChangeIsRoundedAndHasItsDate() {
        #expect(change(from: reading(25, rows: 40_000), to: reading(0, rows: 52_345)) == "About 12,000 more rows since 3 Dec 2026")
        #expect(change(from: reading(25, rows: 52_345), to: reading(0, rows: 40_000)) == "About 12,000 fewer rows since 3 Dec 2026")
        #expect(change(from: reading(25, rows: 40_000), to: reading(3, rows: 52_345))
            == "About 12,000 more rows from 3 Dec 2026 to 25 Dec 2026")
    }

    /// Neither a change is claimed nor that there is none.
    @Test func aChangeOfTheRowsWithinTheErrorIsNotTold() {
        let tenth = "The number of rows is an estimate that can be off by about a tenth, too much to show a change"
        let half = "The number of rows is an estimate that can be off by about half, too much to show a change"
        // PostgreSQL: each number can be off by a tenth of the rows and 50.
        #expect(change(from: reading(25, rows: 1_000), to: reading(0, rows: 1_251)) == tenth)
        #expect(change(from: reading(25, rows: 0), to: reading(0, rows: 40)) == tenth)
        #expect(change(from: reading(25, rows: 7_900), to: reading(0, rows: 10_100)) == "About 2,200 more rows since 3 Dec 2026")
        // InnoDB: half as many and one and a half times as many can be the same.
        #expect(change(from: reading(25, rows: 5_000), to: reading(0, rows: 15_000), on: .mysql) == half)
        #expect(change(from: reading(25, rows: 5_000), to: reading(0, rows: 25_000), on: .mysql)
            == "About 20,000 more rows since 3 Dec 2026")
        // SQL Server names no error.
        #expect(change(from: reading(25, rows: 1_000), to: reading(0, rows: 1_251), on: .sqlserver)
            == "The number of rows is approximate, and it differs too little to show a change")
    }

    @Test func theSizeIsToldWheneverItIsKnown() {
        let giga: Int64 = 1_073_741_824
        func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary) }
        // Nine of a hundred: less than the rows would need.
        #expect(change(from: reading(25, size: 100 * giga), to: reading(0, size: 109 * giga)) == "\(size(9 * giga)) larger since 3 Dec 2026")
        #expect(change(from: reading(25, size: giga), to: reading(0, size: giga - 8_192)) == "\(size(8_192)) smaller since 3 Dec 2026")
        #expect(change(from: reading(25, size: giga), to: reading(0, size: giga)) == "No change in size since 3 Dec 2026")
        #expect(change(from: reading(25, rows: 1_000, size: giga), to: reading(0, rows: 5_000, size: 2 * giga))
            == "About 4,000 more rows, \(size(giga)) larger since 3 Dec 2026")
        #expect(change(from: reading(25, rows: 5_000, size: 2 * giga), to: reading(0, rows: 1_000, size: giga))
            == "About 4,000 fewer rows, \(size(giga)) smaller since 3 Dec 2026")
        // Rows were removed, and the space is not given back at once.
        #expect(change(from: reading(25, rows: 5_000, size: giga), to: reading(0, rows: 1_000, size: 2 * giga))
            == "About 4,000 fewer rows, \(size(giga)) larger since 3 Dec 2026")
        #expect(change(from: reading(25, rows: 5_000, size: giga), to: reading(0, rows: 25_000, size: 2 * giga), on: .mysql)
            == "About 20,000 more rows, about \(size(giga)) larger since 3 Dec 2026")
        #expect(change(from: reading(25, rows: 10), to: reading(0, size: giga)) == nil)
        // InnoDB says the same number until a tenth of the rows has changed.
        #expect(change(from: reading(25, size: giga), to: reading(0, size: giga), on: .mysql)
            == "No change in the estimated size since 3 Dec 2026")

        // The rows almost tripled, which the estimate cannot show. Beside a
        // size nothing is said of them.
        #expect(change(from: reading(25, rows: 1_000_000, size: giga), to: reading(0, rows: 2_900_000, size: 3 * giga), on: .mysql)
            == "About \(size(2 * giga)) larger since 3 Dec 2026")
        #expect(change(from: reading(25, rows: 0, size: 0), to: reading(0, rows: 0, size: 0)) == "No change in size since 3 Dec 2026")
    }

    /// As the size on the same page.
    @Test func theSizeOfPostgresAndSQLServerIsMeasured() {
        let days = [reading(25, size: 100), reading(0, size: 200)]
        #expect(fact(.recorded(TableHistory(days: days)))?.mark == .measured)
        #expect(fact(.recorded(TableHistory(days: days)), on: .mysql)?.mark == .estimated)
        let onSQLServer = fact(.recorded(TableHistory(days: days)), on: .sqlserver)
        #expect(onSQLServer?.mark == .measured && onSQLServer?.note?.contains("about") == false)
        func mark(_ rows: Int64) -> EvidenceMark? {
            fact(.recorded(TableHistory(days: [reading(25, rows: 1_000, size: 100), reading(0, rows: rows, size: 200)])))?.mark
        }
        #expect(mark(1_001) == .measured && mark(9_000) == .estimated)
    }

    // MARK: Which readings, and none

    @Test func theLastMonthIsCompared() {
        let days = [reading(200, rows: 100), reading(40, rows: 10_000), reading(20, rows: 15_000), reading(0, rows: 20_000)]
        let last = fact(.recorded(TableHistory(days: days)))
        #expect(last?.note == "About 10,000 more rows since 18 Nov 2026" && last?.mark == .estimated && last?.value == nil)
        #expect(last?.tellsOfNumber == true)
        // One that was read while the clock was ahead is left out.
        let ahead = fact(.recorded(TableHistory(days: Array(days.suffix(2)) + [reading(-300, rows: 90_000)])))
        #expect(ahead?.note == "About 5,000 more rows since 8 Dec 2026")
    }

    @Test func oneReadingIsNoChange() {
        let first = fact(.recorded(TableHistory(days: [reading(0, rows: 5)])))
        #expect(first?.spoken() == "Change: First recorded today. The change shows after a reading on another day." && first?.tellsOfNumber == false)
        #expect(fact(.recorded(TableHistory(days: [reading(25, rows: 5)])))?.note
            == "Recorded once, on 3 Dec 2026. The change shows after a reading on another day.")
        #expect(fact(.recorded(TableHistory(days: [reading(0, rows: 5)], hasDaysOfAnotherPlace: true)))?.note
            == "First recorded today. Earlier readings are of another server or database of this connection."
            + " The change shows after a reading on another day.")
    }

    @Test(arguments: [
        (ObjectHistory.production, "Not recorded for production connections"),
        (.unsaved, "Not recorded for a connection that is not saved"),
        (.schemaNotRead, "This schema is not read. “Schemas to Index…” sets which are"),
        (.otherDatabase, "Recorded only for the database of the saved connection"),
        (.notCovered(engine: "DynamoDB"), "BerryDB does not record this on DynamoDB"),
        (.unreadable, "The recorded numbers could not be read"),
        (.recorded(TableHistory(days: [])), "No reading of this table yet. The change shows after readings on two days."),
        (
            .recorded(TableHistory(days: [], hasDaysOfAnotherPlace: true)),
            "Earlier readings are of another server or database of this connection. The change shows after readings on two days."
        ),
    ] as [(ObjectHistory, String)])
    func whyThereIsNoChange(_ history: ObjectHistory, _ note: String) {
        let shown = fact(history)
        #expect(shown?.note == note && shown?.mark == .notChecked && shown?.value == nil && shown?.tellsOfNumber == false)
        #expect((shown?.reason != nil) == (history == .production))
        #expect(ObjectText.useNote(for: [IndexInfo(name: "i", isUnique: false, columns: ["a"])], in: history) == nil)
    }

    @Test func numbersThatAreMissingAreNotZero() {
        let shown = fact(.recorded(TableHistory(days: [reading(25), reading(0, rows: 5)])))
        #expect(shown?.note == "The database gave no numbers to compare" && shown?.mark == .notChecked)
        // A later one that has them says more than the first.
        let later = fact(.recorded(TableHistory(days: [reading(40), reading(25, size: 8_192), reading(0, size: 8_192)])))
        #expect(later?.note == "No change in size since 3 Dec 2026")
    }

    /// The rows and the size say then why they are missing. For SQLite it
    /// would be the same words on every table.
    @Test func whatTheOtherFactsSayIsNotSaidAgain() {
        #expect(fact(.recorded(TableHistory(days: [reading(25, rows: 5), reading(0)]))) == nil)
        #expect(fact(.notCovered(engine: "libSQL"), on: .libsql) == nil)
        #expect(fact(.notCovered(engine: "SQLite"), on: .sqlite) == nil)
    }

    // MARK: Indexes

    @Test func anIndexWithoutScansSaysSinceWhen() throws {
        let index = IndexInfo(name: "i", isUnique: false, columns: ["a"])
        let (first, third) = (reading(27).readAt, reading(25).readAt)
        func history(_ use: IndexUse) -> ObjectHistory { .recorded(TableHistory(days: [], indexes: ["i": use])) }
        func line(_ use: IndexUse, of index: BerryDriverKit.IndexInfo) -> String? { ObjectText.use(of: index, in: history(use), locale: british) }
        #expect(line(IndexUse(scans: 0, countsSince: first, wasReset: true), of: index)
            == "0 scans on this server since the counters were reset on 1 Dec 2026; the index may be newer")
        #expect(line(IndexUse(scans: 0, countsSince: first, watchedSince: third), of: index)
            == "0 scans on this server since the counters began on 1 Dec 2026; the index may be newer · "
            + "0 scans in every reading since 3 Dec 2026")
        #expect(line(IndexUse(scans: 0, watchedSince: third), of: index) == "0 uses counted on this server in every reading since 3 Dec 2026")
        #expect(line(IndexUse(scans: 0), of: index) == "0 uses counted on this server, which does not say since when it counts")

        let unused = history(IndexUse(scans: 0, countsSince: first))
        let note = try #require(ObjectText.useNote(for: [index], in: unused))
        #expect(note.contains("end of a month or a year") && note.contains("queries on a standby, whose scans this server"))
        #expect(note.contains("A crash resets the counters"))
        let onStandby = ObjectText.useNote(for: [index], in: history(IndexUse(scans: 0, countsSince: first, isOnStandby: true)))
        #expect(onStandby?.contains("queries on the primary, whose scans this standby does not count") == true)
    }

    /// The start of a server that can clear its counters is no time since when
    /// it counts, and what it counts need not be scans.
    @Test func aLooseStartIsNotNamed() {
        let index = IndexInfo(name: "i", isUnique: false, columns: ["a"]), third = reading(25).readAt
        func history(_ use: IndexUse) -> ObjectHistory { .recorded(TableHistory(days: [], indexes: ["i": use])) }
        let watched = history(IndexUse(scans: 0, countsSince: reading(27).readAt, watchedSince: third, isStartLoose: true))
        #expect(ObjectText.use(of: index, in: watched, locale: british) == "0 uses counted on this server in every reading since 3 Dec 2026")
        #expect(ObjectText.useNote(for: [index], in: watched)?.contains("A restart and some other changes clear the counters") == true)
    }

    @Test func anIndexInUseOrWithoutCountersHasNoLine() {
        let index = IndexInfo(name: "i", isUnique: false, columns: ["a"]), key = IndexInfo(name: "i", isUnique: true, columns: ["a"])
        func history(_ use: IndexUse) -> ObjectHistory { .recorded(TableHistory(days: [], indexes: ["i": use])) }
        #expect(ObjectText.use(of: index, in: history(IndexUse(scans: 4))) == nil)
        #expect(ObjectText.useNote(for: [index], in: history(IndexUse(scans: 4))) == nil)
        #expect(ObjectText.use(of: key, in: history(IndexUse(scans: 0))) == nil)
        #expect(ObjectText.useNote(for: [key], in: history(IndexUse(scans: 0))) == nil)

        #expect(ObjectText.use(of: index, in: history(IndexUse(scans: 0, isCounted: false))) == nil)
        for setting in ["track_counts = off", "AUTO_CLOSE = ON"] {
            let uncounted = ObjectHistory.recorded(TableHistory(
                days: [], indexes: ["i": IndexUse(scans: 0, isCounted: false)], notCounted: .serverDoesNotCount(setting)
            ))
            #expect(ObjectText.useNote(for: [index], in: uncounted) == "This server keeps no count of how often an index is used: \(setting).")
        }
        // Stored by a version that kept no reason.
        #expect(ObjectText.useNote(for: [index], in: history(IndexUse(scans: 0, isCounted: false)))
            == "This server keeps no count of how often an index is used.")
    }

    // MARK: Workspace

    @MainActor
    @Test func theWorkspaceSaysWhyATableHasNoHistory() async throws {
        let vm = try WorkspaceViewModel(storePath: ":memory:")
        let table = SchemaObject(kind: .table, name: "orders", database: "shop")
        func history(_ driver: DriverID, saved: Bool = true, production: Bool = false) async -> ObjectHistory? {
            vm.session = Session(
                id: UUID(), profileID: saved ? UUID() : nil, isProduction: production,
                config: ConnectionConfig(driver: driver, name: "Shop", database: "shop"),
                connection: RecordedConnection(matching: .contains, replies: []), capabilities: Capabilities(),
                dialect: PostgresDialect(), driverDisplayName: driver == .sqlite ? "SQLite" : "PostgreSQL", tunnel: nil,
                recordHistory: false
            )
            return await vm.history(of: table)
        }
        #expect(await history(.sqlite) == .notCovered(engine: "SQLite"))
        #expect(await history(.sqlserver, production: true) == .production)
        #expect(await history(.sqlserver, saved: false) == .unsaved)
        #expect(await history(.dynamodb) == .notCovered(engine: "PostgreSQL"))
        #expect(await history(.postgres, production: true) == .production)
        #expect(await history(.postgres, saved: false) == .unsaved)
        // The connection was not opened from its profile.
        #expect(await history(.postgres) == .otherDatabase)
        #expect(await vm.history(of: SchemaObject(kind: .view, name: "daily", database: "shop")) == nil)
        vm.intelligenceEntitled = false
        #expect(await history(.postgres) == nil)
    }

    @Test func theWorkspaceReadsTheDaysOfTheOpenedPlace() async throws {
        let store = try BerryStore(path: ":memory:")
        let connection = ConnectionProfile(driverID: "postgres", name: "Shop", host: "db.example.com", database: "shop")
        let place = connection.placeFingerprint(database: "shop")
        try store.save(connection)
        try store.updateSchemaGraphState(profileID: connection.id) { $0.objectCount = 1 }
        try store.replaceSchemaStats(profileID: connection.id, place: place, rows: [
            SchemaStatsRecord(profileID: connection.id, database: "shop", name: "orders", rows: 5, updatedAt: now),
        ])
        func history(_ schema: String) async -> ObjectHistory {
            await WorkspaceViewModel.recordedHistory(
                of: SchemaObject(kind: .table, name: "orders", database: schema), profileID: connection.id, place: place, in: store
            )
        }
        guard case .recorded(let read) = await history("shop") else { Issue.record("not recorded"); return }
        #expect(read.days.map(\.rows) == [5])

        try store.saveSchemaScope(profileID: connection.id, selectedSchemas: ["shop"], now: now)
        #expect(await history("archive") == .schemaNotRead)
        let queue = try #require(store.dbQueue)
        try await queue.write { try $0.execute(sql: "DROP TABLE schema_stats_day") }
        #expect(await history("shop") == .unreadable)
    }

    /// What a page reads is of the server that the connection was opened to.
    @MainActor
    @Test func aPageIsGivenTheOpenedPlace() async throws {
        let file = TemporaryStoreFile(), server = StubDatabaseServer()
        defer { file.remove() }
        var profile = server.profile
        let store = try BerryStore(path: file.path)
        try store.save(profile)
        try store.updateSchemaGraphState(profileID: profile.id) { $0.objectCount = 1 }
        try store.replaceSchemaStats(profileID: profile.id, place: profile.placeFingerprint(database: "shop"), rows: [
            SchemaStatsRecord(profileID: profile.id, database: "dbo", name: "orders", rows: 5, updatedAt: now),
        ])
        func history(_ open: (WorkspaceViewModel) async -> Void) async throws -> ObjectHistory? {
            let window = try server.window(on: file.path)
            await open(window)
            defer { window.disconnect() }
            // Only now, so that the schema is not read in the background.
            window.intelligenceEntitled = true
            let orders = try #require(window.objects.first { $0.name == "orders" }), reader = try #require(window.objectReader())
            return await reader.history(orders)
        }

        guard case .recorded(let read)? = try await history({ await $0.connect(profile: profile) }) else {
            Issue.record("not recorded")
            return
        }
        #expect(read.days.map(\.rows) == [5] && !read.hasDaysOfAnotherPlace)

        profile.port = 2
        try store.save(profile)
        guard case .recorded(let moved)? = try await history({ await $0.connect(profile: profile) }) else {
            Issue.record("not recorded")
            return
        }
        #expect(moved.days.isEmpty && moved.hasDaysOfAnotherPlace)

        let archive = DatabaseWorkspaceTarget(profileID: profile.id, database: "archive")
        let ofAnother = try await history { await $0.connectDatabaseWorkspace(archive) }
        #expect(ofAnother == .otherDatabase)
    }

    // MARK: Translation

    @Test(arguments: ["en", "vi"])
    func stringsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        for key in [
            "Change", "about %@ more rows", "about %@ fewer rows", "%@ larger", "%@ smaller",
            "about %@ more rows, %@ larger", "about %@ fewer rows, %@ smaller",
            "no change in size", "no change in the estimated size", "%@ since %@", "%@ from %@ to %@",
            "Recorded once, on %@", "BerryDB does not record this on %@", "0 scans in every reading since %@",
            "0 uses counted on this server in every reading since %@",
            "0 scans on this server since the counters were reset on %@; the index may be newer",
            "0 scans on this server since the counters began on %@; the index may be newer",
        ] {
            let value = try #require(strings[key], "\(key)")
            #expect(value.components(separatedBy: "%@").count == key.components(separatedBy: "%@").count, "\(key)")
        }
    }
}
