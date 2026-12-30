import BerryDriverKit
import BerryDriverSQLite
import BerryDriverSQLServer
import CryptoKit
import Foundation
import GRDB
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryGraph
@testable import BerryStore

/// The store, the server and the clock of one connection.
private struct Scene {
    let store: BerryStore
    var profile: ConnectionProfile
    let clock = ManualClock()
    let late = LateRoutines()
    var limits = RoutinePass.Limits()
    /// When a server that is silent is given up. Never, unless a test says so:
    /// on a busy machine a scripted answer can take longer than a real one may.
    var wait: @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3_600)) }

    init(driver: DriverID = .sqlserver, path: String = ":memory:", keepsTexts: Bool = true) throws {
        store = try BerryStore(path: path)
        profile = ConnectionProfile(
            driverID: driver.rawValue, name: "Shop \(UUID().uuidString)", host: "db.example", database: "shop", keepsRoutineTexts: keepsTexts
        )
        limits.ending = .seconds(240)
        try save()
    }

    private func save() throws {
        try store.save(profile, key: SymmetricKey(size: .bits256))
        let now = clock.now
        try store.updateSchemaGraphState(profileID: profile.id) { $0.lastCheckedAt = now }
    }

    /// Another connection in the same store.
    func beside() throws -> Scene {
        var other = self
        other.profile = ConnectionProfile(driverID: profile.driverID, name: "Beside \(UUID().uuidString)", host: "two.example", database: "shop")
        try other.save()
        return other
    }

    var time: RoutinePass.Clock {
        let clock = clock, start = clock.now
        return .init(now: { clock.now }, uptime: { .seconds(clock.now.timeIntervalSince(start)) }, wait: wait)
    }

    func addTables(_ names: [String]) throws {
        _ = try store.applySchemaListing(
            profileID: profile.id, objects: names.map { SchemaListedObject(database: "dbo", name: $0, kind: "table", fingerprint: nil) },
            relations: nil, now: clock.now
        )
    }

    func pass(
        on server: ScriptedRoutines, areTablesRead: @escaping @Sendable (Duration) async throws -> Bool = { _ in true },
        progress: @escaping @Sendable (RoutineCatalog.Step) async -> Void = { _ in }
    ) -> RoutinePass {
        let time = time
        return RoutinePass(
            store: store, profile: profile, database: "shop",
            source: RoutineSource(reader: server, driver: profile.driver ?? .sqlserver, uptime: time.uptime), limits: limits, clock: time, late: late,
            areTablesRead: areTablesRead, progress: progress
        )
    }

    func state() throws -> SchemaGraphStateRecord { try #require(try store.schemaGraphState(profileID: profile.id)) }

    /// One pass, a minute after the one before.
    @discardableResult
    func read(_ server: ScriptedRoutines, _ reason: RoutineReadingReason = .changed) async throws -> Bool {
        clock.advance(by: 60)
        server.forgetCalls()
        return try await pass(on: server).read(reason, state: try state())
    }

    func catalog() throws -> RoutineCatalog { try #require(try RoutineReader(store: store).catalog(profileID: profile.id)) }
    func routine(_ id: RoutineID) throws -> RoutineInfo { try #require(try catalog().routines.first { $0.id == id }) }
    func text(_ id: RoutineID) throws -> RoutineText? { try RoutineReader(store: store).text(profileID: profile.id, of: id) }
}

@Suite("Reading routines into the store")
struct RoutinePassTests {
    typealias Merge = RoutineMergeTests
    private let one = Merge.routine("one"), two = Merge.routine("two")

    private func sql(_ id: RoutineID, _ body: String = "SELECT 1") -> String { "CREATE PROCEDURE dbo.\(id.name) AS \(body)" }
    private let postgresSQL = "CREATE PROCEDURE dbo.p() LANGUAGE sql AS $$ SELECT 1 $$"

    // MARK: What is asked for

    @Test func aPassReadsOnlyWhatChanged() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        try scene.addTables(["orders"])
        server.put(one, sql(one, "DELETE FROM dbo.orders"))
        server.put(two, sql(two))
        #expect(try await scene.read(server))
        #expect(Set(server.askedTexts) == [one, two])

        #expect(try await scene.read(server))
        #expect(server.names == ["list"])

        server.put(two, sql(two, "SELECT 2"), mark: "2")
        try await scene.read(server)
        #expect(server.askedTexts == [two])
        #expect(try scene.text(two)?.text == sql(two, "SELECT 2"))
        #expect(try scene.catalog().using(TableRef(database: "dbo", name: "orders")).writes.map(\.id) == [one])
        #expect(try scene.catalog().notReadInFull == 0)
    }

    @Test func aRefreshByHandReadsAll() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        for id in [one, two] { server.put(id, sql(id)) }
        try await scene.read(server)
        try await scene.read(server, .asked)
        #expect(Set(server.askedTexts) == [one, two])
        #expect(try scene.state().routinesReadInFullAt == scene.clock.now)
    }

    /// A server without marks, or with ones that do not move, is not trusted
    /// for longer.
    @Test func afterAWeekEveryTextIsReadAgain() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        server.put(one, sql(one))
        try await scene.read(server)
        scene.clock.advance(by: 6 * 86_400)
        try await scene.read(server)
        #expect(server.askedTexts.isEmpty)
        scene.clock.advance(by: 86_400)
        try await scene.read(server)
        #expect(server.askedTexts == [one])
    }

    @Test func whetherAReadingIsDue() throws {
        let scene = try Scene(), now = scene.clock.now
        func isDue(_ reason: RoutineReadingReason, checked: TimeInterval?, full: TimeInterval? = nil, place: String = "here") throws -> Bool {
            var state = try scene.state()
            state.routinesPlace = "here"
            state.routinesCheckedAt = checked.map { now + $0 }
            state.routinesReadInFullAt = full.map { now + $0 }
            return RoutinePass.isDue(reason, state: state, place: place, requestedAt: now - 10, now: now)
        }
        #expect(try isDue(.opened, checked: nil))
        #expect(try !isDue(.opened, checked: -3_500, full: -9_000))
        #expect(try isDue(.opened, checked: -3_500), "a part of the texts was not read yet")
        #expect(try isDue(.opened, checked: -3_700, full: -9_000))
        #expect(try isDue(.opened, checked: 500, full: -9_000))
        #expect(try isDue(.opened, checked: -60, full: -60, place: "elsewhere"))
        #expect(try isDue(.changed, checked: -60))
        // Another window read them while this one waited for its turn.
        #expect(try !isDue(.changed, checked: -5))
        #expect(try isDue(.asked, checked: -5, full: -60))
        #expect(try !isDue(.asked, checked: -5, full: -5))
    }

    @Test func otherSchemasAreReadAtOnce() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), id = scene.profile.id
        try scene.store.saveSchemaScope(profileID: id, selectedSchemas: ["dbo"], now: scene.clock.now)
        server.put(one, sql(one))
        try await scene.read(server)
        func isDue(_ reason: RoutineReadingReason) throws -> Bool {
            let state = try scene.state(), now = scene.clock.now
            return RoutinePass.isDue(reason, state: state, place: state.routinesPlace ?? "", requestedAt: now - 10, now: now)
        }
        #expect(try !isDue(.opened) && !isDue(.changed))
        #expect(try scene.catalog().listGaps == [.outsideScope([])])

        try scene.store.saveSchemaScope(profileID: id, selectedSchemas: nil, now: scene.clock.now)
        #expect(try isDue(.opened) && isDue(.changed) && isDue(.asked))
        #expect(try scene.catalog().listGaps == [.notReadYet])
        let other = RoutineID(kind: .procedure, name: "one", database: "ops")
        server.put(other, "CREATE PROCEDURE ops.one AS SELECT 1")
        try await scene.read(server)
        #expect(try scene.catalog().listGaps.isEmpty)
        #expect(try RoutineReader(store: scene.store).versions(profileID: id, of: other).map(\.changeID) == [nil])
    }

    // MARK: What cannot be read

    @Test func aRefusalLeavesTheOutcomeOfThePass() async throws {
        let scene = try Scene(), server = ScriptedReferences()
        server.put(one, sql(one))
        server.namedError = ServerRefusal.right()
        server.detailError = ServerRefusal.right()
        #expect(try await scene.read(server))
        #expect(try scene.routine(one).uses.gaps == [.missingRight(nil)])
        #expect(try scene.text(one)?.text == sql(one))
        #expect(try scene.catalog().withoutDetails == [one])

        let other = ScriptedRoutines()
        other.put(two, sql(two))
        other.textError = ServerRefusal.right()
        let second = try Scene()
        #expect(try await second.read(other))
        #expect(try second.routine(two).entry.gap == .missingRight(nil))
    }

    /// A deadlock, or a right that is granted later. A reading in the
    /// background leaves it, so that it is not refused each time.
    @Test(arguments: [ServerRefusal.right(), ServerRefusal.failure()])
    func whatWasRefusedIsAskedForAgainByHand(error: DriverError) async throws {
        let scene = try Scene(), server = ScriptedReferences()
        try scene.addTables(["orders"])
        server.put(one, sql(one, "SELECT id FROM dbo.orders"))
        server.detailError = error
        try await scene.read(server)
        #expect(try !scene.routine(one).uses.isReadInFull)
        server.detailError = nil
        server.details = [one: RoutineUses(uses: [Merge.server(Merge.orders, .reads, column: "id")], gaps: [])]
        try await scene.read(server)
        #expect(!server.names.contains("details"))
        try await scene.read(server, .asked)
        #expect(server.calls.filter { $0.name == "details" }.map(\.routines) == [[one]])
        #expect(try scene.routine(one).uses == RoutineUses(uses: [Merge.server(Merge.orders, .reads, column: "id")], gaps: []))
        #expect(try scene.catalog().withoutDetails.isEmpty)
    }

    /// Also where the text itself is not kept.
    @Test(arguments: [true, false])
    func aPassTellsWhichTextsItKnows(keepsTexts: Bool) async throws {
        let scene = try Scene(keepsTexts: keepsTexts), server = ScriptedReferences(), sealed = Merge.routine("sealed")
        server.put(one, RoutineText(text: sql(one), form: .statement, gap: .notGiven))
        server.put(two, sql(two))
        server.put(sealed, RoutineText(form: .statement, gap: .encrypted))
        try await scene.read(server)
        #expect(server.knownTexts == [one, two])
        #expect(try scene.routine(one).uses.gaps.contains(.notGiven))
    }

    /// What was never read goes first, or a right that stays missing would
    /// use up each reading.
    @Test func whatWasRefusedComesLast() async throws {
        var scene = try Scene()
        scene.limits.details = 1
        let server = ScriptedReferences()
        server.put(one, sql(one))
        server.detailError = ServerRefusal.right()
        try await scene.read(server)
        server.detailError = nil
        // It is not newer than the other one.
        server.put(two, sql(two))
        try await scene.store.write { try $0.execute(sql: "UPDATE schema_routine SET firstSeen = '2099-01-01 00:00:00.000'") }
        try await scene.read(server, .asked)
        #expect(server.calls.filter { $0.name == "details" }.map(\.routines) == [[two]])
    }

    /// A column that could not be told can be one of the table that is new.
    @Test func columnsAreAskedForAgainWithOtherTables() async throws {
        let scene = try Scene(), server = ScriptedReferences()
        try scene.addTables(["orders"])
        server.put(one, sql(one, "SELECT id FROM dbo.orders"))
        server.details = [one: RoutineUses(uses: [Merge.server(Merge.orders, .reads)], gaps: [.columnsNotResolved])]
        try await scene.read(server)
        try await scene.read(server)
        #expect(!server.names.contains("details"))
        server.details[one]?.gaps = []
        try scene.addTables(["orders", "items"])
        try await scene.read(server)
        #expect(try scene.routine(one).uses == RoutineUses(uses: [Merge.server(Merge.orders, .reads)], gaps: []))
    }

    /// The names that the server resolves come in one answer for all, and one
    /// that failed must not leave the guesses of the text as all there is.
    @Test(arguments: [true, false], [ServerRefusal.late(), ServerRefusal.failure()])
    func theNamesOfTheServerAreAskedForUntilTheyCome(keepsTexts: Bool, error: DriverError) async throws {
        let scene = try Scene(driver: .postgres, keepsTexts: keepsTexts), server = ScriptedNames()
        let id = RoutineID(kind: .procedure, name: "one()", database: "dbo")
        try scene.addTables(["orders", "items"])
        server.put(id, "CREATE PROCEDURE dbo.one() LANGUAGE sql AS $$ DELETE FROM dbo.orders $$", facts: RoutineFacts(language: "sql", settings: [], events: []))
        server.namedError = error
        #expect(try await scene.read(server) == false)
        #expect(try scene.catalog().withoutDetails == [id])
        #expect(try scene.catalog().using(TableRef(database: "dbo", name: "orders")).writes.map(\.id) == [id])
        #expect(try await scene.read(server) == false)
        #expect(server.names == ["list", "named"])

        server.namedError = nil
        server.named = [id: RoutineUses(uses: [Merge.server(Merge.items, .uses)], gaps: [])]
        #expect(try await scene.read(server))
        #expect(server.names == ["list", "named"])
        let uses = try scene.routine(id).uses
        #expect(uses.isReadInFull)
        #expect(Set(uses.uses) == [Merge.server(Merge.items, .uses), Merge.text(Merge.orders, .writes)])
        try await scene.read(server)
        #expect(server.names == ["list"])
    }

    /// Also where the engine tells nothing about a single routine.
    @Test func readingTheRestReadsTheNames() async throws {
        let scene = try Scene(), server = ScriptedNames()
        server.put(one, sql(one))
        server.namedError = ServerRefusal.failure()
        try await scene.read(server)
        #expect(try scene.catalog().withoutDetails == [one])
        server.namedError = nil
        #expect(try await scene.pass(on: server).readDetails(of: nil, state: try scene.state()))
        #expect(try scene.catalog().withoutDetails.isEmpty)
    }

    @Test func aModuleWithoutTextIsNotReadInFull() async throws {
        let scene = try Scene(), server = ScriptedReferences()
        try scene.addTables(["orders"])
        server.put(one, RoutineText(form: .statement, gap: .encrypted))
        server.named = [one: RoutineUses(uses: [Merge.server(Merge.orders, .uses)], gaps: [])]
        try await scene.read(server)
        let found = try scene.catalog().using(TableRef(database: "dbo", name: "orders"))
        #expect(found.uses.map(\.id) == [one])
        #expect(found.uses.first?.uses.gaps.contains(.encrypted) == true)
        #expect(found.searched == 0)
    }

    /// PostgreSQL ends the statement for all when it cannot write one text,
    /// or when one takes too long.
    @Test func oneBadTextCostsNoOther() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        let ids = (0..<20).map { Merge.routine("p\($0)") }
        for id in ids { server.put(id, sql(id)) }
        server.textErrors = [ids[3]: ServerRefusal.failure(), ids[11]: ServerRefusal.late()]
        #expect(try await scene.read(server) == false)
        #expect(try scene.state().routinesReadInFullAt == nil)
        let read = try scene.catalog().routines
        #expect(read.filter { $0.entry.gap == nil }.count == 18)
        #expect(try scene.routine(ids[3]).entry.gap == .failed(code: "1205"))
        #expect(try scene.routine(ids[11]).entry.gap == .notReadYet)

        server.textErrors = [:]
        #expect(try await scene.read(server))
        #expect(Set(server.askedTexts) == [ids[3], ids[11]])
        #expect(try scene.catalog().notReadInFull == 0)
    }

    /// Each of these questions takes the whole limit in time. The texts are
    /// several parts, and all of them count together.
    @Test(arguments: [ServerRefusal.late(), DriverError.cancelled], [RoutineReadingReason.changed, .asked])
    func aServerThatIsLateForAllIsAskedAFewTimes(error: DriverError, reason: RoutineReadingReason) async throws {
        let scene = try Scene(driver: .postgres), server = ScriptedRoutines()
        for number in 0..<500 { server.put(Merge.routine("p\(number)"), postgresSQL) }
        #expect(RoutineSource.parts(of: server.entries, driver: .postgres).count == 3)
        server.answerLate(by: scene.clock, error: error)
        #expect(try await scene.read(server, reason) == false)
        #expect(server.names.filter { $0 == "texts" }.count == (reason == .asked ? 18 : 4))
        #expect(try scene.catalog().routines.allSatisfy { $0.entry.gap == .notReadYet })

        server.onCall = nil
        #expect(try await scene.read(server))
        #expect(try scene.catalog().notReadInFull == 0)
    }

    /// The time of a pass is over after four late answers. What came is kept, and
    /// the next pass goes on with the parts that were left.
    @Test func slowTextsKeepNoOtherFromBeingRead() async throws {
        let scene = try Scene(driver: .postgres), server = ScriptedNames(), slow = [Merge.routine("p100"), Merge.routine("p400")]
        for number in 0..<500 { server.put(Merge.routine("p\(number)"), postgresSQL) }
        server.answerLate(for: Set(slow), by: scene.clock)
        var unread: [Int] = []
        for _ in 0..<4 {
            #expect(try await scene.read(server) == false)
            unread.append(try scene.catalog().routines.filter { $0.entry.gap == .notReadYet }.count)
            if unread.count == 1 { #expect(server.names.firstIndex(of: "named") == 4, "before the second round") }
        }
        #expect(unread == [28, 7, 2, 2])
        #expect(try Set(scene.catalog().routines.filter { $0.entry.gap == .notReadYet }.map(\.id)) == Set(slow))

        // Another one goes first.
        server.put(one, postgresSQL)
        #expect(try await scene.read(server) == false)
        #expect(server.askedTexts == [one] + slow)
        server.onCall = nil
        #expect(try await scene.read(server))
        #expect(try scene.catalog().notReadInFull == 0)
    }

    /// Also when the server gives no answer at all, which ends the pass.
    @Test(.timeLimit(.minutes(10))) func whatASilentServerWasAskedForComesLast() async throws {
        let isAsked = Gate(), isOver = Gate(), server = ScriptedRoutines()
        var scene = try Scene()
        scene.wait = { _ in await isAsked.wait() }
        for id in [one, two] { server.put(id, sql(id)) }
        server.onCall = { call in
            guard call.name == "texts" else { return }
            await isAsked.open()
            await isOver.wait()
        }
        let pass = scene.pass(on: server), state = try scene.state()
        await #expect(throws: RoutinePass.NoAnswer()) { try await pass.read(.asked, state: state) }
        await isOver.open()
        #expect(scene.late.parts(of: scene.profile.id) == [[one], [two]])
    }

    @Test func aServerThatFailsForAllIsNotAskedForEachText() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        for number in 0..<200 { server.put(Merge.routine("p\(number)"), sql(one)) }
        server.textError = ServerRefusal.failure()
        #expect(try await scene.read(server) == false)
        #expect(server.names.filter { $0 == "texts" }.count == 64)
        server.textError = ServerRefusal.right()
        try await scene.read(server)
        #expect(server.names.filter { $0 == "texts" }.count == 1, "a right is missing for all of them")
    }

    /// Otherwise the texts that the server gives would never be read again.
    @Test func aTextThatAlwaysFailsKeepsNoOtherFromBeingReadAgain() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        for id in [one, two] { server.put(id, sql(id)) }
        server.textErrors = [two: ServerRefusal.failure()]
        try await scene.read(server)
        scene.clock.advance(by: 8 * 86_400)
        try await scene.read(server)
        #expect(server.askedTexts.contains(one))
        try await scene.read(server)
        #expect(!server.askedTexts.contains(one))
    }

    /// Of a numbered procedure the server gives the first part alone, and what
    /// changes there is recorded. Without any text nothing is.
    @Test func aFirstPartIsNotATextThatIsGone() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), reader = RoutineReader(store: scene.store)
        let first = RoutineText(text: sql(one), form: .statement, gap: .notGiven)
        for (answer, unrecorded) in [(first, nil), (RoutineText(form: .statement, gap: .notGiven), .notGiven), (first, nil)] as [(RoutineText, RoutineGap?)] {
            server.put(one, answer)
            try await scene.read(server)
            #expect(server.askedTexts == [one])
            #expect(try reader.unrecordedText(profileID: scene.profile.id, of: one) == unrecorded)
            // Either way the text that is kept is not the whole one of now.
            #expect(try scene.text(one) == first)
            let routine = try scene.routine(one)
            #expect(routine.entry.gap == .notGiven && routine.uses.gaps.contains(.notGiven) && !routine.isReadInFull)
            #expect(try reader.versions(profileID: scene.profile.id, of: one).map(\.entry.gap) == [.notGiven])
        }
    }

    /// The text of the pass before stays, and is asked for again.
    @Test func aLockedTextChangesNothing() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        server.put(one, sql(one))
        try await scene.read(server)
        let before = try scene.store.routineVersions(profileID: scene.profile.id, of: RoutineStorage.key(one))

        server.put(one, RoutineText(form: .statement, gap: .locked), mark: "2")
        server.put(two, RoutineText(form: .statement, gap: .locked))
        #expect(try await scene.read(server) == false)
        #expect(try scene.text(one) == RoutineText(text: sql(one), form: .statement, gap: .locked))
        let after = try scene.store.routineVersions(profileID: scene.profile.id, of: RoutineStorage.key(one))
        #expect(after.map(\.id) == before.map(\.id) && after.map(\.mark) == before.map(\.mark))
        #expect(try scene.routine(two).entry.gap == .notReadYet)

        server.put(one, sql(one, "SELECT 2"), mark: "2")
        server.put(two, sql(two))
        #expect(try await scene.read(server))
        #expect(Set(server.askedTexts) == [one, two])
        #expect(try scene.text(one) == RoutineText(text: sql(one, "SELECT 2"), form: .statement))
    }

    @Test(arguments: [RoutineGap.locked, .notReadYet])
    func aLockedEntryIsNotStored(gap: RoutineGap) async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        server.put(one, sql(one))
        try await scene.read(server)
        server.put(one, RoutineText(form: .statement, gap: gap), mark: "2", facts: RoutineFacts(language: "?", settings: [], events: []))
        server.entries[0].gap = gap
        server.put(two, sql(two))
        server.entries[1].gap = gap
        #expect(try await scene.read(server) == false)
        #expect(server.askedTexts.isEmpty)
        #expect(try scene.catalog().routines.map(\.id) == [one])
        #expect(try scene.routine(one).entry.mark == "1" && scene.routine(one).entry.gap == nil)
    }

    /// One that is not in a list that was cut short can still be there.
    @Test func aListThatWasCutShortRemovesNothing() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        for id in [one, two] { server.put(id, sql(id)) }
        try await scene.read(server)
        server.entries.removeAll { $0.id == two }
        server.listGaps = [.locked]
        #expect(try await scene.read(server) == false)
        #expect(try scene.catalog().routines.count == 2)
        server.listGaps = [.outsideScope(["app"])]
        #expect(try await scene.read(server))
        #expect(try scene.catalog().routines.map(\.id) == [one])
    }

    /// A connection to one database of a MySQL server reads that one alone,
    /// and a routine of another can write its tables.
    @Test func otherDatabasesOfTheServerAreNamed() async throws {
        let scene = try Scene(driver: .mysql), server = ScriptedRoutines(), id = scene.profile.id
        let nightly = RoutineID(kind: .procedure, name: "nightly", database: "ops")
        server.put(one, sql(one))
        server.put(nightly, "CREATE PROCEDURE nightly() SELECT 1")
        try scene.store.saveSchemaScope(profileID: id, selectedSchemas: ["dbo", "ops"], now: scene.clock.now)
        try await scene.read(server)

        // The choice is taken back, and `ops` is still on the server.
        try scene.store.saveSchemaScope(profileID: id, selectedSchemas: nil, now: scene.clock.now)
        server.entries.removeAll { $0.id == nightly }
        server.listGaps = [.outsideScope(["ops"])]
        #expect(try await scene.read(server))
        let catalog = try scene.catalog()
        #expect(catalog.routines.map(\.id) == [one])
        #expect(catalog.listGaps == [.outsideScope(["ops"])])
        #expect(catalog.using(TableRef(database: "dbo", name: "orders")).listGaps == [.outsideScope(["ops"])])
        #expect(try scene.store.schemaChangeMarks(profileID: id).filter { $0.routineCount > 0 }.isEmpty)

        // It is no reason to doubt what was added or removed here.
        server.put(two, sql(two))
        try await scene.read(server)
        let change = try #require(try scene.store.schemaChangeMarks(profileID: id).first { $0.routineCount > 0 }?.id)
        #expect(try RoutineReader(store: scene.store).changes(profileID: id, changeID: change).map(\.kind) == [.added])

        // Chosen again, its routines are not new.
        try scene.store.saveSchemaScope(profileID: id, selectedSchemas: ["dbo", "ops"], now: scene.clock.now)
        #expect(try scene.catalog().listGaps.contains(.notReadYet))
        server.put(nightly, "CREATE PROCEDURE nightly() SELECT 1")
        server.listGaps = []
        try await scene.read(server)
        #expect(try RoutineReader(store: scene.store).versions(profileID: id, of: nightly).map(\.changeID) == [nil])
    }

    /// The end of a wait for a lock says nothing about a name.
    @Test(arguments: [Int32(1222), 601])
    func aLockOnTheReferencesIsAskedForAgain(code: Int32) async throws {
        let scene = try Scene(), server = ScriptedReferences()
        server.put(one, sql(one))
        server.namedError = ServerRefusal.lock(code)
        server.detailError = ServerRefusal.lock(code)
        try await scene.read(server)
        #expect(try scene.routine(one).uses.gaps.contains(.locked))
        server.namedError = nil
        server.detailError = nil
        server.details = [one: RoutineUses(uses: [Merge.server(Merge.orders, .reads)], gaps: [])]
        try await scene.read(server)
        #expect(try scene.routine(one).uses == RoutineUses(uses: [Merge.server(Merge.orders, .reads)], gaps: []))
    }

    @Test func aCancelledPartIsNotAGap() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        for id in [one, two] { server.put(id, sql(id)) }
        let isAsked = Gate()
        server.onCall = { call in
            guard call.name == "texts" else { return }
            await isAsked.open()
            try await Task.sleep(for: .seconds(600))
        }
        let reading = Task { try await scene.read(server) }
        await isAsked.wait()
        reading.cancel()
        await #expect(throws: (any Error).self) { try await reading.value }
        #expect(try scene.catalog().routines.map(\.entry.gap) == [.notReadYet, .notReadYet])
        #expect(try scene.store.currentRoutines(profileID: scene.profile.id).filter { $0.gap != nil }.isEmpty)
    }

    /// The next pass goes on where the time was over.
    @Test func theTimeOfAPassIsBounded() async throws {
        var scene = try Scene()
        scene.limits.background = .seconds(30)
        let server = ScriptedRoutines(), clock = scene.clock
        let ids = (0..<300).map { Merge.routine("p\($0)") }
        for id in ids { server.put(id, sql(id)) }
        server.onCall = { if $0.name == "texts" { clock.advance(by: 40) } }
        #expect(try await scene.read(server) == false)
        #expect(server.askedTexts.count == 204)
        #expect(try scene.state().routinesReadInFullAt == nil)
        #expect(try await scene.read(server))
        #expect(server.askedTexts.count == 96)
        #expect(try scene.state().routinesReadInFullAt != nil)
        #expect(try scene.catalog().notReadInFull == 0)
    }

    /// The time can also be over within a question, on a server that is
    /// silent. What came before it is kept, and scanned.
    @Test(.timeLimit(.minutes(10)), arguments: ["list", "texts", "named", "details"])
    func aServerThatIsSilentEndsThePass(at question: String) async throws {
        let isAsked = Gate(), isOver = Gate(), server = ScriptedReferences()
        var scene = try Scene()
        scene.wait = { _ in await isAsked.wait() }
        try scene.addTables(["orders"])
        server.put(one, sql(one, "DELETE FROM dbo.orders"))
        server.onCall = { call in
            guard call.name == question else { return }
            await isAsked.open()
            await isOver.wait()
        }
        let pass = scene.pass(on: server), state = try scene.state()
        await #expect(throws: RoutinePass.NoAnswer(isListed: question != "list")) { try await pass.read(.asked, state: state) }
        #expect(server.names.last == question)
        await isOver.open()

        let catalog = try RoutineReader(store: scene.store).catalog(profileID: scene.profile.id)
        #expect((catalog == nil) == (question == "list"))
        let isScanned = question == "named" || question == "details"
        #expect(catalog?.using(TableRef(database: "dbo", name: "orders")).writes.count ?? 0 == (isScanned ? 1 : 0))
        #expect(try scene.state().routinesReadInFullAt == nil || question == "details")
        // The next pass goes on.
        server.onCall = nil
        scene.wait = { _ in try await Task.sleep(for: .seconds(3_600)) }
        #expect(try await scene.read(server, .asked))
        #expect(try scene.catalog().notReadInFull == 0)
    }

    /// The names that the server resolves are one more question.
    @Test func afterItsTimeAPassOnlyScans() async throws {
        var scene = try Scene()
        scene.limits.background = .seconds(30)
        let server = ScriptedReferences(), clock = scene.clock
        try scene.addTables(["orders"])
        server.put(one, sql(one, "DELETE FROM dbo.orders"))
        server.onCall = { if $0.name == "texts" { clock.advance(by: 40) } }
        #expect(try await scene.read(server) == false)
        #expect(server.names == ["list", "texts"])
        #expect(try scene.catalog().using(TableRef(database: "dbo", name: "orders")).writes.map(\.id) == [one])
        #expect(try scene.catalog().withoutDetails == [one])
        #expect(try await scene.read(server))
        #expect(server.names == ["list", "named", "details"])
    }

    // MARK: Details

    @Test func detailsStopAtTheirBudget() async throws {
        var scene = try Scene()
        scene.limits.details = 3
        scene.limits.detailsInPart = 2
        let server = ScriptedReferences()
        let ids = (0..<5).map { Merge.routine("p\($0)") }
        for id in ids { server.put(id, sql(id)) }
        try await scene.read(server)
        #expect(server.calls.filter { $0.name == "details" }.count == 3)
        #expect(try scene.catalog().withoutDetails.count == 2)
        try await scene.read(server)
        #expect(server.calls.filter { $0.name == "details" }.count == 2)
        #expect(try scene.catalog().withoutDetails.isEmpty)

        // The same by time.
        var slow = try Scene()
        slow.limits.detailTime = .seconds(20)
        let clock = slow.clock
        server.onCall = { if $0.name == "details" { clock.advance(by: 11) } }
        try await slow.read(server)
        #expect(server.calls.filter { $0.name == "details" }.count == 2)
    }

    /// The text is the same, so what the server told about it holds.
    @Test func aNewTableDoesNotCostTheDetails() async throws {
        let scene = try Scene(), server = ScriptedReferences()
        try scene.addTables(["orders"])
        server.put(one, sql(one, "SELECT id FROM dbo.orders; SELECT id FROM dbo.items"))
        server.details = [one: RoutineUses(uses: [
            Merge.server(Merge.orders, .reads, column: "id"), Merge.server(.notFound("dbo.items"), .reads),
        ], gaps: [])]
        try await scene.read(server)
        try scene.addTables(["orders", "items"])
        try await scene.read(server)
        #expect(!server.names.contains("details") && !server.names.contains("texts"))
        let uses = try scene.routine(one).uses
        #expect(uses.isReadInFull)
        #expect(uses.uses.contains(Merge.server(Merge.orders, .reads, column: "id")))
        #expect(uses.uses.contains(Merge.text(Merge.items, .reads)))
        #expect(!uses.uses.contains { $0.target == .notFound("dbo.items") })
    }

    /// What the server said about a table holds as long as the table is there.
    @Test func aTableThatIsGoneIsNoFactAnyMore() async throws {
        let scene = try Scene(), server = ScriptedReferences()
        let sequence = RoutineUse.Target.object(TableRef(database: "dbo", name: "numbers"))
        try scene.addTables(["orders", "items"])
        for id in [one, two] { server.put(id, sql(id, "SELECT id FROM dbo.orders; SELECT id FROM dbo.items")) }
        server.put(two, sql(two))
        server.details = [
            one: RoutineUses(uses: [Merge.server(Merge.orders, .reads), Merge.server(Merge.items, .reads)], gaps: []),
            two: RoutineUses(uses: [Merge.server(sequence, .uses)], gaps: []),
        ]
        try await scene.read(server)

        try scene.addTables(["orders"])
        server.details[one] = RoutineUses(uses: [Merge.server(Merge.orders, .reads), Merge.server(.notFound("dbo.items"), .reads)], gaps: [])
        // The time is over before the details.
        var short = scene
        short.limits.details = 0
        try await short.read(server)
        let waiting = try scene.routine(one).uses
        #expect(!waiting.uses.contains { $0.target == Merge.items })
        #expect(waiting.uses.contains(Merge.server(Merge.orders, .reads)))
        #expect(waiting.gaps == [.notReadYet])

        try await scene.read(server)
        #expect(server.calls.filter { $0.name == "details" }.map(\.routines) == [[one]], "a sequence is in no list, and not gone")
        #expect(try scene.routine(one).uses.isReadInFull)
        #expect(try scene.routine(one).uses.uses.contains(Merge.server(.notFound("dbo.items"), .reads)))
        #expect(try scene.routine(two).uses.uses == [Merge.server(sequence, .uses)])
    }

    @Test func readingTheRestKeepsWhatItReadWhenStopped() async throws {
        var scene = try Scene()
        scene.limits.details = 0
        let server = ScriptedReferences(), ids = (0..<5).map { Merge.routine("p\($0)") }
        for id in ids { server.put(id, sql(id)) }
        try await scene.read(server)
        #expect(try scene.catalog().withoutDetails.count == 5)

        let isAsked = Gate()
        server.forgetCalls()
        server.onCall = { [server] call in
            guard call.name == "details", server.calls.filter({ $0.name == "details" }).count == 3 else { return }
            await isAsked.open()
            try await Task.sleep(for: .seconds(600))
        }
        let pass = scene.pass(on: server), state = try scene.state()
        let reading = Task { _ = try await pass.readDetails(of: nil, state: state) }
        await isAsked.wait()
        reading.cancel()
        await #expect(throws: (any Error).self) { try await reading.value }
        #expect(try scene.catalog().withoutDetails.count == 3)
    }

    @Test func aRoutineThatIsNamedIsReadAgain() async throws {
        let scene = try Scene(), server = ScriptedReferences()
        for id in [one, two] { server.put(id, sql(id)) }
        try await scene.read(server)
        server.forgetCalls()
        #expect(try await scene.pass(on: server).readDetails(of: [two], state: try scene.state()))
        #expect(server.calls == [ScriptedRoutines.Call(name: "details", routines: [two])])
    }

    /// The names of the other scope are not those of this one.
    @Test func aChangedScopeEndsAPass() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), store = scene.store, id = scene.profile.id
        server.put(one, sql(one))
        server.onCall = { call in
            if call.name == "texts" { try store.updateSchemaGraphState(profileID: id) { $0.selectedSchemas = #"["app"]"# } }
        }
        await #expect(throws: CancellationError.self) { try await scene.read(server) }
    }

    // MARK: Passwords

    /// The store compresses a text, so both the values and the bytes of its
    /// files are searched.
    @Test func theTextIsMaskedBeforeItIsStored() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "berrydb-routines-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let scene = try Scene(path: folder.appending(path: "store.sqlite").path)
        let server = ScriptedReferences()
        let facts = RoutineFacts(
            signature: "@token nvarchar(20) = N'sig-4Tz8wQ'", runsAs: .account("payroll-9Xv2"), settings: ["app.api_key=set-6Rm3pL"], events: []
        )
        server.put(one, "CREATE PROCEDURE dbo.one @token nvarchar(20) = N'def-2Hn5kD' AS DECLARE @pwd AS nvarchar(50) = N'txt-7Kq9zB' SELECT 1", facts: facts)
        // Passwords for other servers, two of them in text that runs.
        server.put(two, sql(two, [
            "EXEC sp_addlinkedserver @server = 'db', @provstr = 'Server=db;Pwd=srv-3Vb7xT'",
            "EXEC ('SELECT * FROM OPENROWSET(''MSOLEDBSQL'', ''Server=db;UID=sa;Pwd=dyn-5Jd2rW'', ''SELECT 1'') AS r')",
            "EXEC ('CREATE USER a IDENTIFIED BY ''ora-6Tc9mL''') AT ora",
        ].joined(separator: "; ")))
        server.detailError = DriverError.queryFailed(message: "Login failed for err-8Js4mC", code: 18_456, fields: ServerErrorFields())
        try await scene.read(server)
        server.put(one, "CREATE PROCEDURE dbo.one AS DECLARE @pwd AS nvarchar(50) = N'txt-7Kq9zB' SELECT 2", mark: "2", facts: facts)
        try await scene.read(server)

        let secrets = ["4Tz8wQ", "9Xv2", "6Rm3pL", "2Hn5kD", "7Kq9zB", "8Js4mC", "3Vb7xT", "5Jd2rW", "6Tc9mL"]
        let id = scene.profile.id
        var values = try scene.store.routineVersions(profileID: id, of: RoutineStorage.key(one)).compactMap(\.text)
        #expect(values.count == 2)
        let masked = try #require(try scene.text(two)?.text)
        #expect(masked.contains("@provstr") && masked.contains("OPENROWSET") && masked.contains("IDENTIFIED BY"), "masked, and not dropped")
        values += try await scene.store.read { db in
            try ["schema_routine", "schema_routine_use", "schema_graph_state", "schema_change"].flatMap { table in
                try Row.fetchAll(db, sql: "SELECT * FROM \(table)").flatMap { row in row.databaseValues.map(\.description) }
            }
        }
        for secret in secrets { #expect(values.filter { $0.contains(secret) }.isEmpty, "\(secret)") }
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let bytes = try Data(contentsOf: file)
            for secret in secrets { #expect(bytes.range(of: Data(secret.utf8)) == nil, "\(secret) in \(file.lastPathComponent)") }
        }
    }

    /// The texts are read, scanned and dropped.
    @Test func aConnectionWithoutTextsKeepsTheUsesAlone() async throws {
        let scene = try Scene(keepsTexts: false), server = ScriptedRoutines()
        try scene.addTables(["orders"])
        server.put(one, sql(one, "DELETE FROM dbo.orders"))
        #expect(try await scene.read(server))
        #expect(try scene.text(one) == RoutineText(form: .statement, gap: .notKept))
        let catalog = try scene.catalog()
        #expect(catalog.using(TableRef(database: "dbo", name: "orders")).writes.map(\.id) == [one])
        #expect(catalog.notReadInFull == 0)
        try await scene.read(server)
        #expect(server.askedTexts.isEmpty)
        // With other names the text can say something else, and there is none
        // to scan.
        try scene.addTables(["orders", "items"])
        try await scene.read(server)
        #expect(server.askedTexts == [one])
    }

    /// A row that keeps texts under a connection whose checked settings do
    /// not.
    @Test func theCheckedSettingsDecideAboutTexts() async throws {
        var scene = try Scene()
        scene.profile.keepsRoutineTexts = false
        let server = ScriptedRoutines()
        server.put(one, sql(one))
        try await scene.read(server)
        #expect(try scene.store.routineVersions(profileID: scene.profile.id, of: RoutineStorage.key(one)).compactMap(\.text).isEmpty)
        #expect(try scene.routine(one).entry.gap == .notKept)
    }

    // MARK: Others

    /// The list of changes for other programs is about tables.
    @Test func aChangeOfRoutinesAloneIsNotGivenToOutsideTools() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        try scene.addTables(["orders"])
        server.put(one, sql(one))
        try await scene.read(server)
        let before = try GraphReader(store: scene.store).changes(profileID: scene.profile.id, since: nil, limit: 50).entries
        server.put(one, sql(one, "SELECT 2"), mark: "2")
        server.put(two, sql(two))
        try await scene.read(server)
        let marks = try GraphReader(store: scene.store).changeMarks(profileID: scene.profile.id)
        #expect(marks.first?.routineCount == 2)
        #expect(try GraphReader(store: scene.store).changes(profileID: scene.profile.id, since: nil, limit: 50).entries == before)
    }

    @Test func aPassTellsHowFarItIs() async throws {
        let scene = try Scene(), server = ScriptedReferences(), steps = Mutex<[RoutineCatalog.Step]>([])
        server.put(one, sql(one))
        _ = try await scene.pass(on: server, progress: { step in steps.withLock { $0.append(step) } }).read(.asked, state: try scene.state())
        let heard = steps.withLock { $0 }
        #expect(heard == [
            .listing, .texts(done: 0, total: 1), .texts(done: 1, total: 1), .details(done: 0, total: 1), .details(done: 1, total: 1),
        ])
    }

    /// Before each part of the details, so a refresh of the tables goes first.
    /// A person waits for both, and the background leaves the rest.
    @Test func eachPartOfTheDetailsLooksForTheTables() async throws {
        var scene = try Scene()
        scene.limits.detailsInPart = 1
        let server = ScriptedReferences(), waits = Mutex<[Duration]>([])
        for id in [one, two] { server.put(id, sql(id)) }
        let background = scene.pass(on: server, areTablesRead: { most in
            waits.withLock { $0.append(most) }
            return false
        })
        #expect(try await background.read(.changed, state: try scene.state()))
        #expect(waits.withLock { $0 } == [.zero] && !server.names.contains("details"))
        #expect(try scene.catalog().withoutDetails.count == 2)

        waits.withLock { $0 = [] }
        let byHand = scene.pass(on: server, areTablesRead: { most in
            waits.withLock { heard in
                heard.append(most)
                return heard.count < 2
            }
        })
        #expect(try await byHand.readDetails(of: nil, state: try scene.state()) == false)
        #expect(waits.withLock { $0 } == [byHand.limits.answer, byHand.limits.answer])
        #expect(try scene.catalog().withoutDetails.count == 1)
    }
}

// MARK: - On connections

/// A connection whose catalog is a scripted one.
private actor CatalogConnection: DriverConnection {
    nonisolated let id = UUID()
    nonisolated let catalog: any Introspector
    private(set) var isClosed = false

    init(_ catalog: any Introspector) { self.catalog = catalog }

    nonisolated func execute(_ sql: String) -> AsyncThrowingStream<ResultEvent, Error> { AsyncThrowingStream { $0.finish() } }
    nonisolated func cancelCurrentQuery() {}
    func setDatabase(_ name: String) async throws {}
    nonisolated var introspector: any Introspector { catalog }
    func ping() async -> Bool { !isClosed }
    func close() async { isClosed = true }
}

/// Gives the connections of a test, by the name of its configuration.
private struct CatalogDriver: DatabaseDriver {
    static let id = DriverID.sqlserver
    static let displayName = "Scripted"
    static let capabilities = Capabilities()
    static let dialect: any SQLDialect = SQLServerDialect()
    static let catalogs = Mutex<[String: any Introspector]>([:])
    static let opened = Mutex<[String: [CatalogConnection]]>([:])

    init() {}

    func connect(_ config: ConnectionConfig) async throws -> any DriverConnection {
        guard let catalog = Self.catalogs.withLock({ $0[config.name] }) else { throw DriverError.connectionFailed("Too many connections.") }
        let connection = CatalogConnection(catalog)
        Self.opened.withLock { $0[config.name, default: []].append(connection) }
        return connection
    }

    static func connections(of name: String) -> [CatalogConnection] { opened.withLock { $0[name] ?? [] } }
}

@Suite("Readings of routines on a connection of their own")
struct RoutineHarvestTests {
    private let one = RoutineMergeTests.routine("one")

    private func session(of scene: Scene, isProduction: Bool = false, catalog: any Introspector) -> Session {
        let config = ConnectionConfig(driver: .sqlserver, name: scene.profile.name, database: "shop")
        return Session(
            id: UUID(), profileID: scene.profile.id, isProduction: isProduction, config: config, connection: CatalogConnection(catalog),
            capabilities: Capabilities(), dialect: SQLServerDialect(), driverDisplayName: "Scripted", tunnel: nil, recordHistory: false
        )
    }

    private func connections() -> MetadataConnections { MetadataConnections(driverType: { _ in CatalogDriver.self }) }

    private func tables(of scene: Scene, _ introspector: ScriptedIntrospector = ScriptedIntrospector()) -> HarvestCoordinator {
        HarvestCoordinator(store: scene.store, introspector: { _ in introspector })
    }

    private func harvest(of scene: Scene) -> RoutineHarvest { RoutineHarvest(store: scene.store, limits: scene.limits, clock: scene.time) }

    @Test func connectingAgainWithinAnHourSendsNothing() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), name = scene.profile.name
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        CatalogDriver.catalogs.withLock { $0[name] = server }
        let harvest = harvest(of: scene), tables = tables(of: scene), session = session(of: scene, catalog: server)
        let first = await harvest.read(scene.profile, on: session, reason: .opened, connections: connections(), tables: tables)
        #expect(first == .read(isComplete: true))
        #expect(server.askedTexts == [one])
        let used = CatalogDriver.connections(of: name)
        #expect(used.count == 1)
        #expect(await used.first?.ping() == false)
        #expect(used.first?.id != session.connection.id)

        server.forgetCalls()
        scene.clock.advance(by: 1_800)
        let again = await harvest.read(scene.profile, on: session, reason: .opened, connections: connections(), tables: tables)
        #expect(again == .notNeeded)
        #expect(server.calls.isEmpty && CatalogDriver.connections(of: name).count == 1)
    }

    @Test func connectingDoesNotReadAllTexts() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), name = scene.profile.name
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        CatalogDriver.catalogs.withLock { $0[name] = server }
        try await scene.read(server)
        server.forgetCalls()
        scene.clock.advance(by: 7_200)
        let session = session(of: scene, catalog: server)
        let outcome = await harvest(of: scene).read(
            scene.profile, on: session, reason: .opened, connections: connections(), tables: tables(of: scene)
        )
        #expect(outcome == .read(isComplete: true))
        #expect(server.names == ["list"])
    }

    @Test func productionStoresNothing() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), name = scene.profile.name
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        CatalogDriver.catalogs.withLock { $0[name] = server }
        let session = session(of: scene, isProduction: true, catalog: server)
        let harvest = harvest(of: scene), tables = tables(of: scene)
        for reason in [RoutineReadingReason.opened, .changed, .asked] {
            let outcome = await harvest.read(scene.profile, on: session, reason: reason, connections: connections(), tables: tables)
            #expect(outcome == .notNeeded)
        }
        let details = await harvest.readDetails(scene.profile, on: session, of: nil, connections: connections(), tables: tables)
        #expect(details == .notNeeded)
        #expect(server.calls.isEmpty && CatalogDriver.connections(of: name).isEmpty)
        #expect(try scene.store.currentRoutines(profileID: scene.profile.id).isEmpty)
    }

    /// The connection of the session is never used in its place.
    @Test func withoutASecondConnectionNothingIsRead() async throws {
        let scene = try Scene(), server = ScriptedRoutines()
        let session = session(of: scene, catalog: server)
        let outcome = await harvest(of: scene).read(
            scene.profile, on: session, reason: .asked, connections: connections(), tables: tables(of: scene)
        )
        #expect(outcome == .noConnection)
        #expect(server.calls.isEmpty)
    }

    /// One text that does not come holds up no table.
    @Test func aTableReadingDoesNotWaitForRoutines() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), name = scene.profile.name
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        let isAsked = Gate(), isOver = Gate()
        server.onCall = { call in
            guard call.name == "texts" else { return }
            await isAsked.open()
            await isOver.wait()
        }
        CatalogDriver.catalogs.withLock { $0[name] = server }
        let introspector = ScriptedIntrospector()
        introspector.seed(tables: 2)
        let tables = tables(of: scene, introspector), harvest = harvest(of: scene), session = session(of: scene, catalog: server)
        let pool = connections(), profile = scene.profile
        let reading = Task { await harvest.read(profile, on: session, reason: .asked, connections: pool, tables: tables) }
        await isAsked.wait()
        let outcome = await tables.request(.userAction, for: profile.id)
        guard case .updated = outcome else { Issue.record("the tables were not read: \(outcome)"); return }

        // It ends without its statement, as on a server that cannot stop one.
        await harvest.cancel(profileID: profile.id)
        #expect(await reading.value == .cancelled)
        await isOver.open()
    }

    @Test func aRefusedListIsAFailure() async throws {
        let scene = try Scene(), server = ScriptedRoutines(), name = scene.profile.name
        server.listError = ServerRefusal.right()
        CatalogDriver.catalogs.withLock { $0[name] = server }
        let outcome = await harvest(of: scene).read(
            scene.profile, on: session(of: scene, catalog: server), reason: .asked, connections: connections(), tables: tables(of: scene)
        )
        #expect(outcome == .failed(.permissionDenied))
        #expect(try RoutineReader(store: scene.store).catalog(profileID: scene.profile.id) == nil)
    }

    /// One server that is silent keeps its own reading from ending well, and
    /// no other one from its turn.
    @Test(.timeLimit(.minutes(10))) func aServerThatIsSilentHoldsUpNoOther() async throws {
        let isAsked = Gate(), isOver = Gate(), isGivenUp = Mutex(false)
        let silent = ScriptedRoutines(), server = ScriptedRoutines()
        silent.onCall = { _ in
            await isAsked.open()
            await isOver.wait()
        }
        server.put(one, "CREATE PROCEDURE dbo.one AS SELECT 1")
        var scene = try Scene()
        scene.wait = { _ in
            if isGivenUp.withLock({ $0 }) { try await Task.sleep(for: .seconds(3_600)) }
            await isAsked.wait()
        }
        let other = try scene.beside(), name = scene.profile.name, otherName = other.profile.name
        CatalogDriver.catalogs.withLock {
            $0[name] = silent
            $0[otherName] = server
        }
        let harvest = harvest(of: scene), pool = connections()
        let first = await harvest.read(
            scene.profile, on: session(of: scene, catalog: silent), reason: .asked, connections: pool, tables: tables(of: scene)
        )
        #expect(first == .failed(.timeout))
        isGivenUp.withLock { $0 = true }
        let second = await harvest.read(
            other.profile, on: session(of: other, catalog: server), reason: .asked, connections: pool, tables: tables(of: other)
        )
        #expect(second == .read(isComplete: true))
        await isOver.open()
    }

    /// What it has read is stored by the time `cancel` returns, so that a
    /// connection can be deleted then.
    @Test func aStoppedReadingWritesNothingLater() async throws {
        var scene = try Scene()
        scene.limits.details = 0
        let server = ScriptedReferences(), ids = (0..<5).map { RoutineMergeTests.routine("p\($0)") }
        for id in ids { server.put(id, "CREATE PROCEDURE dbo.\(id.name) AS SELECT 1") }
        try await scene.read(server)
        server.forgetCalls()
        let isAsked = Gate(), isOver = Gate()
        server.onCall = { [server] call in
            guard call.name == "details", server.calls.filter({ $0.name == "details" }).count == 3 else { return }
            await isAsked.open()
            await isOver.wait()
        }
        let harvest = harvest(of: scene), session = session(of: scene, catalog: server), tables = tables(of: scene)
        let pool = connections(), profile = scene.profile
        CatalogDriver.catalogs.withLock { $0[profile.name] = server }
        let reading = Task { await harvest.readDetails(profile, on: session, of: nil, connections: pool, tables: tables) }
        await isAsked.wait()
        await harvest.cancel(profileID: profile.id)
        #expect(try scene.catalog().withoutDetails.count == 3)
        #expect(await reading.value == .cancelled)
        await isOver.open()
        #expect(try scene.catalog().withoutDetails.count == 3)
    }
}
