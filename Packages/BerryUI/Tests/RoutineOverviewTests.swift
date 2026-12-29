import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation
import Testing

@testable import BerryUI

/// What the page of a function, procedure or trigger says, and what the page of
/// a table says about those that use it.
@Suite("Pages of routines")
struct RoutineOverviewTests {
    typealias Samples = ListedRoutines

    private static let orders = Samples.table("orders")

    private func use(_ routines: [RoutineInfo], gaps: [RoutineGap] = [], views: [ViewSources] = []) -> RoutineCatalog.TableUse {
        Samples.catalog(routines, listGaps: gaps, views: views).using(Self.orders)
    }

    private func rows(_ use: RoutineCatalog.TableUse) -> [TableRoutineRow] { TableRoutineRow.rows(of: use, on: Self.orders) }

    /// What the page of a table says below its rows.
    private func said(_ use: RoutineCatalog.TableUse, on driver: DriverID = .postgres) -> [String] {
        let routines = TableRoutines(use, on: Self.orders)
        let read = " " + L("Last read on \(RoutinesText.date(Samples.readAt))."), found = RoutineWording.found(routines, on: driver)
        #expect(found.hasSuffix(read))
        return [String(found.dropLast(read.count))] + RoutineWording.canBeMissing(routines, on: driver)
    }

    private func used(
        _ action: RoutineUse.Action, _ basis: RoutineUse.Basis = .text, column: String? = nil, of table: String = "orders"
    ) -> RoutineUse {
        RoutineUse(target: .object(Samples.table(table)), column: column, action: action, basis: basis)
    }

    // MARK: The page of a routine

    @Test func whatWasNotReadStandsFirst() {
        #expect(RoutineWording.missing(Samples.closeMonth) == [RoutineWords.reason(.runTimeStatement)])
        #expect(RoutineWording.missing(Samples.info(Samples.id("p"))).isEmpty)
    }

    /// The store tells it later than the server tells the call, so it stands
    /// in the row of the call and moves nothing.
    @Test func aCalledRoutineThatWasNotReadIsMarkedInItsRow() {
        let calls = RoutineUseRow.rows(of: Samples.closeMonth.uses.uses, doing: .calls)
        #expect(calls.map { RoutineWording.note(on: $0, Samples.recorded) } == [L("Not read in full")])
        #expect(calls.map { RoutineWording.note(on: $0) } == [""])
        #expect(RoutinePart.parts(of: Samples.closeMonth.id).last == .calledBy)
    }

    @Test func nothingCallsATrigger() {
        for kind in RoutineID.Kind.allCases {
            let parts = RoutinePart.parts(of: Samples.id("p", kind, on: kind == .trigger ? "orders" : nil))
            #expect(parts.contains(.calledBy) == (kind != .trigger))
            #expect(parts.contains(.properties) && parts.contains(.writes))
        }
    }

    @Test func whatTheServerAndTheTextSayStaysApart() {
        let uses = [used(.writes, .server, column: "id"), used(.writes, .server, column: "total"), used(.writes), used(.reads)]
        let rows = RoutineUseRow.rows(of: uses, doing: .writes)
        #expect(rows.map(\.basis) == [.server, .text])
        #expect(rows.map(\.columns) == [["id", "total"], []])
        #expect(rows.map(\.basis.mark) == [EvidenceMark.measured, .estimated])
        #expect(uses.prefix(3).map { $0.evidence(readAt: nil).mark } == uses.prefix(3).map(\.basis.mark))
        #expect(RoutineUseRow.rows(of: uses, doing: .calls).isEmpty)
    }

    /// A trigger can name the rows of its statement so.
    @Test func anUnknownNameIsNotCalledAMissingTable() {
        let row = RoutineUseRow(target: .notFound("new_rows"), basis: .text, synonym: nil, columns: [])
        #expect(RoutineWording.note(on: row) == L("Not known to BerryDB. The text itself can define this name."))
        let object = ObjectSamples.object("p", .procedure, schema: "shop")
        #expect(RoutineWording.name(of: row.target, besides: object) == "new_rows")
        #expect(RoutineWording.name(of: .object(Self.orders), besides: object) == "orders")
        let either = RoutineUse.Target.oneOf([Self.orders, TableRef(database: "app", name: "orders")])
        #expect(RoutineWording.name(of: either, besides: object) == "orders, app.orders")
    }

    @Test func aLaterChangeWithTheSameTextIsNamed() {
        let id = Samples.id("p"), text = "CREATE PROCEDURE p AS SELECT 1", masked = text + " -- " + SQLSecretRedactor.mask
        func remarks(_ text: String, kept: String?, since: TimeInterval) -> Int {
            var recorded = RecordedRoutine()
            recorded.versions[id] = .init(text: kept, since: Samples.readAt.addingTimeInterval(since))
            return RoutineWording.unexplainedChange(Samples.info(id, text: text, changedAt: Samples.readAt), recorded).count
        }
        #expect(remarks(text, kept: text, since: -60) == 1)
        #expect(remarks(masked, kept: masked, since: -60) == 2)
        // Read after it was changed, another text, or none that is kept.
        #expect(remarks(text, kept: text, since: 60) == 0)
        #expect(remarks(text, kept: "CREATE PROCEDURE p AS SELECT 2", since: -60) == 0)
        #expect(remarks(text, kept: nil, since: -60) == 0)
        #expect(RoutineWording.unexplainedChange(Samples.info(id, text: text, changedAt: Samples.readAt), nil).isEmpty)
    }

    @Test func thePropertiesNameTheAccount() {
        let values = RoutineWording.properties(of: Samples.closeMonth, on: .postgres).map(\.value)
        #expect(values == [L("Procedure"), "plpgsql", L("its owner, \(Samples.owner)"), "search_path=shop"])
        #expect(RoutineWording.account(.owner(nil)) == L("its owner"))
        #expect(RoutineWording.account(.account("")) == RoutinesText.account(""))
        #expect(RoutineWording.account(.account("app")) == "app")
        #expect(RoutineWording.account(.caller) == L("whoever runs it"))
    }

    private func times(_ facts: RoutineFacts, text: String? = nil, on driver: DriverID = .postgres) -> String? {
        let trigger = Samples.info(Samples.id("t", .trigger, on: "orders"), text: text, facts: facts)
        return RoutineWording.properties(of: trigger, on: driver).first { $0.label == L("Runs on") }?.value
    }

    /// Those that no driver lists, such as a change of the schema.
    @Test func aTriggerWithoutKnownStatementsSaysOthers() {
        #expect(times(RoutineFacts(settings: [], timing: "BEFORE", events: [])) == "BEFORE " + L("other statements"))
        #expect(times(RoutineFacts(settings: [], timing: "AFTER", events: [.insert, .delete])) == "AFTER INSERT, DELETE")
        #expect(times(RoutineFacts(settings: [], events: [])) == nil)
    }

    /// The list of the server has no word for TRUNCATE, and the text does.
    @Test func aTriggerOfPostgresNamesTruncate() {
        func text(_ events: String, _ rest: String = "FOR EACH STATEMENT EXECUTE FUNCTION log()") -> String {
            "CREATE TRIGGER t AFTER \(events) ON shop.orders \(rest)"
        }
        let insert = RoutineFacts(settings: [], timing: "AFTER", events: [.insert])
        #expect(times(insert, text: text("INSERT OR TRUNCATE")) == "AFTER INSERT, TRUNCATE")
        #expect(times(RoutineFacts(settings: [], timing: "AFTER", events: []), text: text("TRUNCATE")) == "AFTER TRUNCATE")
        #expect(times(insert, text: text("INSERT")) == "AFTER INSERT")
        #expect(times(insert, text: text("INSERT", "FOR EACH ROW EXECUTE FUNCTION log('no TRUNCATE ON it')")) == "AFTER INSERT")
        #expect(times(insert, text: text("INSERT OR TRUNCATE"), on: .mysql) == "AFTER INSERT")
    }

    @Test func twoTriggersOfOneNameAreBothShown() {
        let ids = ["orders", "customers"].map { Samples.id("log", .trigger, on: $0) }
        #expect(ids.map(RoutineWording.kind) == ["shop.orders", "shop.customers"].map { RoutinesText.kind(.trigger, on: $0) })
        let object = ObjectSamples.object("log", .trigger, schema: "shop")
        let recorded = RecordedRoutine(of: object, in: Samples.catalog(ids.map { Samples.info($0) })) { _ in [] }
        #expect(Set(recorded.callers.keys) == Set(ids))
    }

    /// The word of the server and that of the text differ for a call too.
    @Test func aCallerSaysHowItIsKnown() {
        let called = Samples.id("send_mail"), told = Samples.id("told"), found = Samples.id("found")
        func calling(_ id: RoutineID, _ basis: RoutineUse.Basis) -> RoutineInfo {
            Samples.info(id, [RoutineUse(target: .routine(called), action: .calls, basis: basis)])
        }
        let catalog = Samples.catalog([
            Samples.info(called, callers: [.routine(told), .routine(found), .view(Samples.table("open_orders"))]),
            calling(told, .server), calling(found, .text), Samples.routine(Samples.id("sealed"), unread: .encrypted),
        ])
        let recorded = RecordedRoutine(of: ObjectSamples.object("send_mail", .procedure, schema: "shop"), in: catalog) { _ in [] }
        #expect(recorded.callers[called]?.map(\.basis) == [.server, .text, .text])
        #expect(recorded.unread == [Samples.id("sealed")] && recorded.canBeMissing == [called: 1] && recorded.searched == 3)
        #expect(
            RoutineWording.callersCanBeMissing(recorded, of: called, on: .postgres) == [L("Not read in full, so they can call it too: \(1)")]
        )
    }

    /// Neither itself nor a caller that is listed.
    @Test func onlyOthersCanBeMissingAmongTheCallers() {
        let called = Samples.id("send_mail"), caller = Samples.id("daily"), call = RoutineUse(target: .routine(called), action: .calls, basis: .text)
        let own = Samples.info(called, gaps: [.runTimeStatement], callers: [.routine(caller)])
        let listed = Samples.info(caller, [call], gaps: [.runTimeStatement])
        func recorded(_ routines: [RoutineInfo]) -> RecordedRoutine {
            RecordedRoutine(of: ObjectSamples.object("send_mail", .procedure, schema: "shop"), in: Samples.catalog(routines)) { _ in [] }
        }
        #expect(RoutineWording.callersCanBeMissing(recorded([own, listed]), of: called, on: .postgres).isEmpty)
        let other = Samples.routine(Samples.id("sealed"), unread: .encrypted)
        #expect(recorded([own, listed, other]).canBeMissing == [called: 1])
    }

    /// In the language of the test run. `scripts/check-ui-texts.py` compares
    /// the tables of both.
    @Test func everyReasonHasWords() {
        let gaps: [RoutineGap] = [
            .missingRight(nil), .missingRight("TRIGGER"), .encrypted, .tooLong(bytes: 2_000_000), .notGiven, .notReadYet, .locked, .notSupported,
            .failed(code: "42"), .failed(code: nil), .otherLanguage("c"), .notKept, .notMasked, .outsideScope([]), .outsideScope(["app"]),
            .partOfExtension("pgcrypto"), .runTimeStatement, .columnsNotResolved, .dependsOnCaller("orders"), .callsUnread(Samples.id("p")), .unknown,
        ]
        let words = RoutineWording.missing(Samples.info(Samples.id("p"), gaps: gaps))
        #expect(words.count == gaps.count && !words.contains(""))
        #expect(Set(RoutinePart.allCases.map(RoutineWording.title)).count == RoutinePart.allCases.count)
        #expect(RoutineWording.notSearched(.sqlserver).hasPrefix(RoutineWording.notSearched(.mysql)))
        #expect(RoutineWording.notSearched(.sqlserver).hasSuffix(L("Other databases were not searched.")))
        // It has no rules and no jobs.
        #expect(RoutineWording.notSearched(.sqlite) == L("Other applications were not searched."))

        let connections: [StoredSchemaStatus.Connection] = [
            .production, .unsaved, .otherDatabase, .notCovered, .notOpen, .saved(hasSchemas: true),
        ]
        let states: [StoredRoutines<Int>] = [.schemaNotRead, .unreadable] + connections.map { connection in
            StoredRoutines<Int>.notRead(StoredSchemaStatus(connection: connection, state: nil))
        }
        let reasons = states.map { UnreadRoutinesReason($0) }
        #expect(Set(reasons.map(\.words)).count == states.count)
        // The screen of all routines would only repeat the other reasons.
        #expect(reasons.map(\.action) == [.chooseSchemas, nil, .open, nil, nil, nil, nil, .read])
    }

    /// The button is the one that helps, and why a reading stopped is said.
    @Test func aReadingThatStoppedSaysWhy() {
        let stopped = StoredSchemaPanel.showing(error: .timeout).status
        let reason = UnreadRoutinesReason(StoredRoutines<Int>.notRead(stopped))
        #expect(reason.words == RoutineWording.notReadYet + " " + stopped.explanation && reason.action == .read)
        let large = StoredSchemaPanel.showing(checked: Samples.readAt, objects: 30_000, hint: "selectSchemas").status
        #expect(UnreadRoutinesReason(StoredRoutines<Int>.notRead(large)).action == .chooseSchemas)
    }

    // MARK: The page of a table

    @Test func theTriggersOfTheTableStandFirstAndThenThoseThatWrite() {
        let found = rows(use(Samples.shop, views: Samples.views))
        #expect(found.map(\.routine.name) == ["sync_orders", "close_month", "daily_mail"])
        #expect(found.map(\.way) == [.writes, .writes, .through(Samples.table("open_orders"))])
        #expect(found.map(\.mark) == [EvidenceMark.measured, .estimated, .estimated])
        #expect(found.map(\.isOfTable) == [true, false, false])

        let both = Samples.routine(Samples.id("p"), writes: ["orders"], reads: ["orders"])
        #expect(rows(use([both])).map(\.way) == [.writesAndReads])
    }

    /// The server names the reading alone, so the write has a line and a mark
    /// of its own.
    @Test func aWriteThatOnlyTheTextSaysStandsAlone() {
        let found = rows(use([Samples.info(Samples.id("p"), [used(.reads, .server), used(.writes)])]))
        #expect(found.map(\.way) == [.writes, .reads])
        #expect(found.map(\.mark) == [EvidenceMark.estimated, .measured])
    }

    @Test func aUseThroughAViewHasItsOwnLine() {
        let mail = Samples.info(Samples.id("daily_mail"), [used(.reads, .server, of: "open_orders")])
        let found = rows(use([mail], views: Samples.views))
        #expect(found.map(\.way) == [.through(Samples.table("open_orders"))])
        #expect(found.map { RoutineWording.way($0.way) } == [RoutinesText.through("shop.open_orders")])
    }

    /// It writes to the table itself and reads two views of it. The screen of
    /// all routines has as many.
    @Test func aRoutineThatUsesTheTableIsNotListedForItsViewsToo() {
        let views = Samples.views + [ViewSources(view: Samples.table("late_orders"), sources: [Self.orders])]
        let both = Samples.routine(Samples.id("both"), writes: ["orders"], reads: ["open_orders", "late_orders"])
        let mail = Samples.routine(Samples.id("mail"), reads: ["open_orders", "late_orders"])
        let catalog = Samples.catalog([both, mail], views: views), found = TableRoutines(catalog.using(Self.orders), on: Self.orders)
        #expect(found.rows.map(\.routine) == [both.id, mail.id] && found.count == 2)
        #expect(found.rows.map(\.way) == [.writes, .through(Samples.table("open_orders"))])
        #expect(RoutineList(catalog).use(of: Self.orders).found == Set(found.rows.map(\.routine)))
        #expect(RoutineList(catalog).use(of: Self.orders).through == [mail.id: "shop.open_orders"])
    }

    /// Only its columns are not known then, and the row says none.
    @Test func missingDetailsAreNoMark() {
        let waiting = Samples.routine(Samples.id("waiting"), writes: ["orders"], gaps: [.notReadYet])
        let builds = Samples.routine(Samples.id("builds"), writes: ["orders"], gaps: [.notReadYet, .runTimeStatement])
        #expect(rows(use([waiting, builds])).map(\.isReadInFull) == [true, false])
        // The review of a change says the same.
        #expect(RoutineReach.User.all(in: use([waiting, builds]), of: Self.orders).map(\.isReadInFull) == [true, false])
    }

    /// It runs at each change, so a cut list must not leave it out.
    @Test func aTriggerStandsBeforeManyThatWrite() {
        let writers = (0..<30).map { Samples.routine(Samples.id("import_\($0)"), writes: ["orders"]) }
        let trigger = Samples.routine(Samples.id("audit", .trigger, on: "orders"), writes: ["audit_log"])
        let found = TableRoutines(use(writers + [trigger]), on: Self.orders)
        #expect(found.rows.first?.routine == trigger.id)
        #expect(found.rows.count == TableRoutines.mostRows && found.isCut && found.count == 31)
        // One routine can have two rows.
        let twice = TableRoutines(use([Samples.info(Samples.id("p"), [used(.reads, .server), used(.writes)])]), on: Self.orders)
        #expect(twice.rows.count == 2 && twice.count == 1 && !twice.isCut)
    }

    /// Also one that writes to it, names it, or uses it by a view.
    @Test func everyTriggerOfTheTableSaysWhenItRuns() {
        let runs = RoutineWording.way(.trigger)
        let uses: [(use: RoutineUse, way: TableRoutineRow.Way)] = [
            (used(.writes), .writes), (used(.named), .named), (used(.reads, of: "open_orders"), .through(Samples.table("open_orders"))),
        ]
        for (one, way) in uses {
            let own = Samples.info(Samples.id("own", .trigger, on: "orders"), [one])
            let other = Samples.info(Samples.id("other", .trigger, on: "bills"), [one])
            let found = rows(use([other, own], views: Samples.views))
            #expect(found.map(\.routine) == [own.id, other.id] && found.map(\.way) == [way, way])
            #expect(found.map { RoutineWording.ways(of: $0) } == [runs + " · " + RoutineWording.way(way), RoutineWording.way(way)])
        }
        let silent = rows(use([Samples.info(Samples.id("own", .trigger, on: "orders"))]))
        #expect(silent.map { RoutineWording.ways(of: $0) } == [runs])
    }

    @Test func aTurnedOffTriggerIsMarked() {
        #expect(rows(use(Samples.shop)).filter(\.isDisabled).map(\.routine.name) == ["sync_orders"])
        let off = Samples.routine(Samples.id("t", .trigger, on: "orders"), isDisabled: true)
        #expect(RoutineWording.properties(of: off, on: .postgres).last?.value == L("Turned off"))
    }

    /// Both lists have it, though its text does not name its table.
    @Test func aTriggerOfTheTableIsListedAndSaysWhatElseItWrites() {
        let audit = Samples.routine(Samples.id("audit", .trigger, on: "orders"), writes: ["audit_log"]), catalog = Samples.catalog([audit])
        let found = rows(catalog.using(Self.orders))
        #expect(found.map(\.way) == [.trigger])
        #expect(found.map(\.alsoWrites) == [[Samples.table("audit_log")]])
        #expect(RoutineList(catalog).use(of: Self.orders).found == [audit.id])
    }

    @Test func aTableSaysWhichRoutinesCanBeMissing() {
        #expect(said(use(Samples.shop)).contains(RoutinesText.canBeMissing(1)))
        let onSQLServer = said(use([]), on: .sqlserver)
        #expect(onSQLServer.contains(L("SQL Server lists only what the account may see.")))
        // The line below says that they were not searched.
        #expect(!onSQLServer.contains(L("Other databases were not searched.")))
        // Said once, by the right that is missing.
        let right = RoutineGap.missingRight("VIEW DEFINITION")
        #expect(RoutineWording.listGaps([right], on: .sqlserver) == [RoutineWords.listReason(right)])
        #expect(RoutineWording.listGaps([.locked], on: .sqlserver).count == 2)
    }

    @Test func anEmptyResultSaysHowManyWereRead() {
        let routines = (0..<412).map { Samples.info(Samples.id("p\($0)")) }
        #expect(said(use(routines)) == [RoutinesText.noneNames(among: 412)])
        #expect(said(use(routines + [Samples.closeMonth])).first == L("Found among \(413) functions, procedures and triggers."))
        #expect(said(use([Samples.closeMonth])).first == L("Found in the only function, procedure or trigger that was read."))
        // The server names the use, and the text was not read.
        let sealed = Samples.routine(Samples.id("sealed"), writes: ["orders"], basis: .server, unread: .encrypted)
        #expect(said(use([sealed])).first == L("The server also names those whose text was not searched. Texts searched: \(0)"))
    }

    /// "Among the 0 that were read" is no answer.
    @Test func aDatabaseWithoutRoutinesSaysSo() {
        let none = L("No functions, procedures or triggers in the list of the server") + "."
        #expect(said(use([])) == [none])
        #expect(said(use([]), on: .sqlite) == [L("No triggers") + "."] && said(use([]), on: .libsql) == [L("No triggers") + "."])
        // One is in the list, and its text can name the table.
        let sealed = Samples.routine(Samples.id("sealed"), unread: .encrypted)
        #expect(said(use([sealed])) == [RoutinesText.noneNames(among: 0), RoutinesText.canBeMissing(1)])
    }

    @Test func anAccountWithoutTheRightMakesNoClaim() {
        let right = RoutineGap.missingRight("TRIGGER")
        #expect(said(use([], gaps: [right])) == [RoutinesText.noneNames(among: 0), RoutineWords.listReason(right)])
    }

    @Test func aNarrowScopeIsNamedInTheSentence() {
        for scope in [RoutineGap.outsideScope(["app", "audit"]), .outsideScope([])] {
            #expect(said(use([], gaps: [scope])).last == RoutineWords.listReason(scope))
        }
    }
}
