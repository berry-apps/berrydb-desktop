import BerryCore
import BerryDriverKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryUI

/// Changes of functions, procedures and triggers for tests of the history.
enum ChangedRoutines {
    static let trigger = RoutineID(kind: .trigger, name: "log_insert", database: "shop", table: TableRef(database: "shop", name: "orders"))
    static let procedure = RoutineID(kind: .procedure, name: "close_month", database: "shop")

    static func version(
        _ id: Int64, of routine: RoutineID = procedure, _ facts: RoutineFacts = RoutineFacts(settings: [], events: []), gap: RoutineGap? = nil,
        firstSeen: Date = ListedRoutines.readAt, removedAt: Date? = nil
    ) -> RoutineVersion {
        RoutineVersion(
            id: id, entry: RoutineEntry(id: routine, facts: facts, isRebuilt: false, gap: gap), firstSeen: firstSeen, removedAt: removedAt
        )
    }

    static func row(_ kind: RoutineChange.Kind = .changed, _ before: RoutineVersion? = nil, _ after: RoutineVersion? = nil) -> RoutineChangeRow {
        RoutineChangeRow(RoutineChange(kind: kind, before: before, after: after))
    }

    static func mark(
        _ id: Int64, tables: Int = 0, added: Int = 0, changed: Int = 0, removed: Int = 0, gaps: String? = nil
    ) -> SchemaChangeRecord {
        SchemaChangeRecord(
            id: id, profileID: UUID(), at: ListedRoutines.readAt.addingTimeInterval(Double(id) * 86_400), added: tables, changed: 0,
            removed: 0, relationsAdded: 0, relationsRemoved: 0, routinesAdded: added, routinesChanged: changed, routinesRemoved: removed,
            routineListGaps: gaps
        )
    }
}

@MainActor
@Suite("History of functions, procedures and triggers")
struct RoutineHistoryTests {
    typealias Changed = ChangedRoutines

    private struct Unreadable: Error {}

    /// What a reading closure and its test share.
    @MainActor
    private final class Shared<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private func compared(_ old: String?, _ new: String?, facts: RoutineFacts? = nil) throws -> (text: RoutineTextChange, notes: [String]) {
        let none = RoutineFacts(settings: [], events: [])
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2, facts ?? none))
        var texts: [Int64: String] = [:]
        texts[1] = old
        texts[2] = new
        let text = try RoutineTextChange(row, texts: texts)
        return (text, RoutineHistoryText.notes(on: text, of: row))
    }

    // MARK: Texts

    @Test func aBodyIsComparedLineByLine() throws {
        let old = "CREATE PROCEDURE close_month AS\r\nBEGIN\r\n  UPDATE orders SET done = 1;\r\nEND"
        let (text, notes) = try compared(old, old.replacingOccurrences(of: "done = 1", with: "done = 2"))
        guard case .compared(let comparison, isSpacingAlone: false) = text else {
            Issue.record("it is \(text)")
            return
        }
        #expect(comparison.before.filter { $0.isDifferent }.map(\.text) == ["  UPDATE orders SET done = 1;\n"])
        #expect(comparison.after.filter { $0.isDifferent }.map(\.text) == ["  UPDATE orders SET done = 2;\n"])
        #expect(notes.isEmpty)
    }

    @Test func spacingAloneIsSaid() throws {
        let (text, notes) = try compared("BEGIN\n  x;\nEND", "BEGIN\n\n    x;\nEND")
        guard case .compared(let comparison, isSpacingAlone: true) = text else {
            Issue.record("it is \(text)")
            return
        }
        #expect(!comparison.showsDifference && notes == [L("Only spaces and line breaks differ.")])
    }

    /// The mask hides what is different, which is not the same as no change.
    @Test func aChangeThatTheMaskHidesIsSaid() throws {
        let masked = "CREATE USER app PASSWORD '\(SQLSecretRedactor.mask)'"
        let (text, notes) = try compared(masked, masked)
        #expect(text == .same(isMasked: true))
        #expect(notes == [L("The kept text is the same."), L("A masked value can be what changed.")])
        #expect(try compared("a", "a").notes == [L("The kept text is the same.")])
        // Beside every comparison: such a change makes no version.
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2))
        #expect(RoutineHistoryText.notes(on: [row], gaps: []) == [RoutineWords.maskedText() + " " + RoutineHistoryText.maskAlone])
        #expect(RoutineHistoryText.notes(on: [Changed.row(.added, nil, Changed.version(2))], gaps: []).isEmpty)
    }

    @Test func aTextThatIsNotThereIsNoEmptyText() throws {
        let gone = Changed.row(.changed, nil, Changed.version(2))
        #expect(try RoutineTextChange(gone, texts: [2: "x"]) == .earlierGone)
        #expect(!RoutineHistoryText.notes(on: .earlierGone, of: gone).isEmpty)

        let locked = Changed.row(.changed, Changed.version(1), Changed.version(2, gap: .encrypted))
        let text = try RoutineTextChange(locked, texts: [1: "x"])
        #expect(text == .missing(.encrypted))
        let notes = RoutineHistoryText.notes(on: text, of: locked)
        #expect(notes == [L("The texts cannot be compared.") + " " + RoutineWords.reason(.encrypted)])
        #expect(try compared(nil, "x").text == .missing(nil))
        #expect(try compared(nil, "x").notes == [L("The texts cannot be compared.")])
    }

    /// Its page is gone, so the history is where it can still be read.
    @Test(arguments: [RoutineChange.Kind.removed, .noLongerListed])
    func whatIsGoneShowsItsLastText(kind: RoutineChange.Kind) throws {
        let gone = Changed.row(kind, Changed.version(1)), body = "CREATE PROCEDURE close_month AS\nSELECT 1"
        #expect(gone.showsText)
        let text = try RoutineTextChange(gone, texts: [1: body])
        guard case .last(let last) = text else {
            Issue.record("it is \(text)")
            return
        }
        #expect(last.before.map(\.text) == [body + "\n"] && last.before.filter { $0.isDifferent }.isEmpty)
        #expect(RoutineHistoryText.notes(on: text, of: gone).isEmpty)
        #expect(RoutineHistoryText.notes(on: [gone], gaps: []) == [RoutineWords.maskedText()])

        let long = try RoutineTextChange(gone, texts: [1: String(repeating: "x\n", count: 1_000)])
        #expect(RoutineHistoryText.notes(on: long, of: gone) == [L("Only the first part of the text is shown.")])

        let locked = Changed.row(kind, Changed.version(1, gap: .encrypted)), none = try RoutineTextChange(locked, texts: [:])
        #expect(none == .missing(.encrypted))
        #expect(RoutineHistoryText.notes(on: none, of: locked) == [L("No text of it is kept.") + " " + RoutineWords.reason(.encrypted)])
        #expect(!Changed.row(.added, nil, Changed.version(2)).showsText && !Changed.row(.nowListed, nil, Changed.version(2)).showsText)
    }

    /// The sidebar names a trigger without its table, and the history also has
    /// those that were removed.
    @Test func whatTheSidebarMeansIsFound() {
        let object = ObjectSamples.object("log", .trigger, schema: "shop")
        let ids = ["orders", "bills", "old"].map { ListedRoutines.id("log", .trigger, on: $0) }
        let recorded = ids + [Changed.trigger, ListedRoutines.id("log")]
        #expect(RoutineHistory.routines(of: object, in: recorded, stored: [ids[1], Changed.trigger]) == [ids[1]])
        #expect(RoutineHistory.routines(of: object, in: recorded, stored: Set(ids.prefix(2))) == Array(ids.prefix(2)))
        #expect(RoutineHistory.routines(of: object, in: recorded, stored: []) == ids)
        #expect(RoutineHistory.routines(of: object, in: [Changed.trigger], stored: []).isEmpty)
    }

    /// A printed value lands in a log.
    @Test func aPrintedChangeHoldsNoText() throws {
        let facts = RoutineFacts(settings: ["app.key=zq918273"], events: [])
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2, facts))
        #expect(!row.attributes.isEmpty)
        let text = try RoutineTextChange(row, texts: [1: "a", 2: "zq918273"])
        let last = try RoutineTextChange(Changed.row(.removed, Changed.version(1)), texts: [1: "zq918273"])
        for value in [row, text, last] as [Any] {
            var dumped = ""
            dump(value, to: &dumped)
            #expect(!dumped.contains("zq918273") && !"\(value)".contains("zq918273"))
        }
    }

    // MARK: Facts

    @Test func aFactAloneHasNoTextComparison() throws {
        let old = RoutineFacts(language: "plpgsql", signature: "(id integer)", runsAs: .caller, settings: [], events: [])
        var new = old
        new.signature = "(id bigint)"
        new.runsAs = .owner(nil)
        new.settings = ["search_path=shop"]
        let row = Changed.row(.changed, Changed.version(1, old), Changed.version(2, new))
        #expect(row.attributes == [
            .init(name: .rule("signature"), before: .text("(id integer)"), after: .text("(id bigint)")),
            .init(name: .rule("runs_as"), before: .text(L("whoever runs it")), after: .text(L("its owner"))),
            .init(name: .rule("settings"), before: .none, after: .text("search_path=shop")),
        ])
        #expect(row.attributes.map(SchemaChangeText.before).last == L("none"))
        let text = try RoutineTextChange(row, texts: [1: "BEGIN END", 2: "BEGIN END"])
        #expect(text == .same(isMasked: false) && RoutineHistoryText.notes(on: text, of: row).isEmpty)
        // Nothing says that the text is the same when it is not known.
        let missing = L("The texts cannot be compared.")
        #expect(RoutineHistoryText.notes(on: .missing(.encrypted), of: row) == [missing + " " + RoutineWords.reason(.encrypted)])
        #expect(RoutineHistoryText.notes(on: .missing(nil), of: row) == [missing])
    }

    /// They can be what changed, and no masked value has to be.
    @Test func factsThatCannotBeReadAreSaid() throws {
        let rows = [
            Changed.row(.changed, Changed.version(1, gap: .unknown), Changed.version(2)),
            Changed.row(.changed, Changed.version(1), Changed.version(2, gap: .unknown)),
        ]
        for row in rows {
            let text = try RoutineTextChange(row, texts: [1: SQLSecretRedactor.mask, 2: SQLSecretRedactor.mask])
            #expect(RoutineHistoryText.notes(on: text, of: row) == [L("The kept text is the same."), RoutineWords.reason(.unknown)])
        }
    }

    /// What the server does not say is not "none".
    @Test func aFactThatIsNotKnownIsSaidSo() {
        let known = RoutineFacts(language: "sql", settings: [], timing: "AFTER", events: [.insert, .update])
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2, known))
        #expect(row.attributes.map(\.name) == [.rule("language"), .rule("runs_at")])
        #expect(row.attributes.map(SchemaChangeText.before) == [L("not known"), L("not known")])
        #expect(row.attributes.map(SchemaChangeText.after) == ["sql", "AFTER INSERT, UPDATE"])
        // Facts that this version of the app cannot read are no difference.
        #expect(Changed.row(.changed, Changed.version(1, gap: .unknown), Changed.version(2, known)).attributes.isEmpty)
        // The store keeps no name of an account.
        let owner = RoutineFacts(runsAs: .owner(nil), settings: [], events: []), other = RoutineFacts(runsAs: .account(""), settings: [], events: [])
        let account = Changed.row(.changed, Changed.version(1, owner), Changed.version(2, other)).attributes
        #expect(account.map(SchemaChangeText.after) == [L("another account")])
    }

    @Test func aTriggerThatWasTurnedOffIsSaid() throws {
        func version(_ id: Int64, _ isDisabled: Bool?) -> RoutineVersion {
            Changed.version(id, of: Changed.trigger, RoutineFacts(settings: [], timing: "AFTER", events: [.insert], isDisabled: isDisabled))
        }
        let off = Changed.row(.changed, version(1, false), version(2, true))
        #expect(off.turned == .turnedOff && off.attributes.isEmpty)
        #expect(RoutineHistoryText.turned(.turnedOff) == L("The trigger was turned off."))
        let text = try RoutineTextChange(off, texts: [1: "x", 2: "x"])
        #expect(RoutineHistoryText.notes(on: text, of: off).isEmpty)
        #expect(Changed.row(.changed, version(1, true), version(2, false)).turned == .turnedOn)
        #expect(Changed.row(.added, nil, version(2, true)).turned == .isOff)
        #expect(Changed.row(.added, nil, version(2, false)).turned == nil)
        #expect(Changed.row(.removed, version(1, true)).turned == nil)
        // Nothing says that it was on before.
        let unknown = Changed.row(.changed, version(1, nil), version(2, true))
        #expect(unknown.turned == nil)
        #expect(unknown.attributes.map(SchemaChangeText.before) == [L("not known")])
        #expect(unknown.attributes.map(SchemaChangeText.after) == [L("Turned off")])
    }

    // MARK: What the history cannot tell

    /// The list of SQL Server leaves out what the account may not see, without
    /// a word about it.
    @Test func whatAnAccountMayNotSeeCanLookRemoved() {
        let sqlServer = RoutineHistory.Setting(driver: .sqlserver), seen = L("SQL Server lists only what the account may see.")
        let removed = Changed.row(.removed, Changed.version(1)), added = Changed.row(.added, nil, Changed.version(2))
        #expect(RoutineHistoryText.notes(on: [removed], gaps: [], sqlServer).first == seen)
        #expect(RoutineHistoryText.notes(on: [added], gaps: [], sqlServer).first == seen)
        #expect(!RoutineHistoryText.notes(on: [removed], gaps: [], .init(driver: .postgres)).contains(seen))
        let changed = Changed.row(.changed, Changed.version(1), Changed.version(2))
        #expect(!RoutineHistoryText.notes(on: [changed], gaps: [], sqlServer).contains(seen))
        #expect(RoutineHistoryText.limits(sqlServer, gap: nil) == RoutineHistoryText.maskAlone + " " + seen)
        #expect(RoutineHistoryText.limits(.init(driver: .mysql), gap: nil) == RoutineHistoryText.maskAlone)
    }

    /// Only the facts are compared then, so an empty history does not say that
    /// the text is the same as before.
    @Test func aTextThatIsNotKeptMakesNoChange() {
        let alone = L("A change of the text alone is not recorded.")
        let off = L("This connection does not keep the text of functions, procedures and triggers.") + " " + alone
        let setting = RoutineHistory.Setting(driver: .postgres, keepsTexts: false)
        #expect(RoutineHistoryText.limits(setting, gap: nil) == off)
        #expect(RoutineHistoryText.limits(setting, gap: .encrypted) == off)
        let changed = Changed.row(.changed, Changed.version(1), Changed.version(2))
        #expect(RoutineHistoryText.notes(on: [changed], gaps: [], setting) == [off])
        #expect(RoutineHistoryText.limits(.init(driver: .postgres), gap: .encrypted) == RoutineWords.reason(.encrypted) + " " + alone)
    }

    /// A change that the tables share has the time of their check, and what
    /// happened to a trigger can be later than that.
    @Test func aLaterReadingSaysWhenItWas() {
        let at = ListedRoutines.readAt, later = at.addingTimeInterval(360)
        let read = L("Functions, procedures and triggers were read on \(ReadTime.withDay(later)).")
        let added = Changed.row(.added, nil, Changed.version(2, firstSeen: later))
        #expect(RoutineHistoryText.notes(on: [added], gaps: [], at: at) == [read])
        let removed = Changed.row(.removed, Changed.version(1, removedAt: later))
        #expect(RoutineHistoryText.notes(on: [removed], gaps: [], at: at).first == read)
        #expect(RoutineHistoryText.notes(on: [added], gaps: [], at: later).isEmpty)
        #expect(RoutineHistoryText.notes(on: [added], gaps: [], at: later.addingTimeInterval(-30)).isEmpty)
    }

    /// Versions are deleted one by one, so a change can have lost some.
    @Test func aChangeThatLostSomeOfItsRoutinesIsKnown() {
        let mark = Changed.mark(2, tables: 1, changed: 2), row = Changed.row(.changed, Changed.version(1), Changed.version(2))
        var detail = SchemaHistoryModel.Detail(markID: 2, object: nil)
        detail.routines = [row]
        #expect(!detail.lacksRoutines(of: mark))
        detail.isLoading = false
        #expect(detail.lacksRoutines(of: mark))
        #expect(!detail.lacksRoutines(of: Changed.mark(2, changed: 1)))
        // Without any the window says that nothing is left.
        detail.routines = []
        #expect(!detail.lacksRoutines(of: mark))
        detail.isFirstRecord = true
        #expect(detail.lacksRoutines(of: mark))
        // What is filtered lists one of them.
        var filtered = SchemaHistoryModel.Detail(markID: 2, object: nil, routine: Changed.procedure)
        filtered.routines = [row]
        filtered.isLoading = false
        #expect(!filtered.lacksRoutines(of: mark))
    }

    /// Below many tables nobody finds them. The line is there while they are
    /// read, so that nothing moves, and leads nowhere until then.
    @Test func aLineAboveTheTablesLeadsToTheRoutines() {
        let mark = Changed.mark(2, tables: 1, changed: 1), row = Changed.row(.changed, Changed.version(1), Changed.version(2))
        let bills = GraphReader.ChangeEntry(
            at: mark.at, kind: .added, database: "shop", name: "bills", objectKind: "table", diff: nil, relation: nil
        )
        var detail = SchemaHistoryModel.Detail(markID: 2, object: nil)
        // Without a table above them they are at the top themselves.
        #expect(!detail.leadsToRoutines(of: mark))
        detail.groups.append([bills])
        #expect(detail.leadsToRoutines(of: mark) && !detail.hasRoutines(of: mark))
        #expect(!detail.leadsToRoutines(of: Changed.mark(2, tables: 1)))
        detail.routines = [row]
        detail.isLoading = false
        #expect(detail.leadsToRoutines(of: mark) && detail.hasRoutines(of: mark))
        // Their versions are gone, and a line below the tables says so.
        detail.routines = []
        #expect(detail.leadsToRoutines(of: mark) && detail.hasRoutines(of: mark))
        // The history of one table lists none.
        var filtered = SchemaHistoryModel.Detail(markID: 2, object: SchemaObjectKey(database: "shop", name: "bills", kind: "table"))
        filtered.groups.append([bills])
        #expect(!filtered.leadsToRoutines(of: mark))
    }

    // MARK: Lists

    @Test func noLongerListedIsNotRemoved() {
        let gone = Changed.row(.noLongerListed, Changed.version(1)), removed = Changed.row(.removed, Changed.version(1))
        #expect(RoutineHistoryText.caption(of: gone) == L("Procedure") + " · " + RoutineWords.change(.noLongerListed))
        #expect(RoutineHistoryText.caption(of: removed) == L("Procedure") + " · " + L("Removed"))
        #expect(RoutineHistoryText.change(.noLongerListed) == nil && RoutineHistoryText.symbol(.noLongerListed) != RoutineHistoryText.symbol(.removed))
        // The reason stands above them, and only where one is in doubt.
        #expect(RoutineHistoryText.notes(on: [gone], gaps: [.locked, .locked]) == [RoutineWords.listReason(.locked), RoutineWords.maskedText()])
        #expect(RoutineHistoryText.notes(on: [removed], gaps: [.locked]) == [RoutineWords.maskedText()])

        let gaps = #"[{"notSupported":{}}]"#
        #expect(RoutineHistoryText.summary(of: Changed.mark(1, removed: 1)) == RoutineWords.change(.removed))
        #expect(RoutineHistoryText.summary(of: Changed.mark(1, removed: 1, gaps: gaps)) == RoutineWords.change(.noLongerListed))
        #expect(RoutineHistoryText.summary(of: Changed.mark(1, added: 1, changed: 1, gaps: gaps))
            == RoutineWords.change(.nowListed) + " · " + RoutineWords.change(.changed))
    }

    @Test func theFirstReadingSaysFromWhen() {
        let from = ListedRoutines.readAt
        let text = RoutineHistoryText.recorded(from: from)
        // On that day the time tells whether a change came first.
        #expect(text.contains(from.formatted(date: .abbreviated, time: .shortened)))
        #expect(StoredSchemaPanel.showing(checked: from, objects: 1, routinesFrom: from).status.routinesFrom == from)
        // What happened after the first check is counted beside it.
        let first = SchemaChangeText.summary(of: Changed.mark(1, tables: 4, changed: 2), isFirstRecord: true)
        #expect(first == L("First recorded check: \(4) objects") + " · " + L("Changes to functions, procedures and triggers: \(2)"))
    }

    /// The picker lists one row for each, and a row leads back to it.
    @Test func eachRoutineIsOneChoice() throws {
        let table = SchemaObjectKey(database: "shop", name: "orders", kind: "table")
        let other = RoutineID(kind: .trigger, name: "log_insert", database: "shop", table: TableRef(database: "shop", name: "lines"))
        let elsewhere = RoutineID(kind: .trigger, name: "log_insert", database: "shop", table: TableRef(database: "old", name: "lines"))
        let older = RoutineID(kind: .trigger, name: "log_insert", database: "shop", table: TableRef(database: "older", name: "lines"))
        let sum = RoutineID(kind: .aggregate, name: "total", database: "shop"), function = RoutineID(kind: .function, name: "total", database: "shop")
        let routines = [Changed.trigger, other, elsewhere, older, function, sum]
        let choices = SchemaObjectPicker.Choices([table], routines)
        #expect(choices.objects.first?.name == "orders")
        #expect(Set(choices.objects.map(\.id)).count == 7)
        let expected: [SchemaObjectPicker.Choice] = [.object(table)] + routines.map { .routine($0) }
        #expect(choices.objects.compactMap { choices[$0] } == expected)
    }

    // MARK: Model

    @Test func routinesFollowTheTablesOfAChange() async {
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2))
        let asked = Shared<[String]>([])
        let marks = [Changed.mark(3, changed: 1), Changed.mark(2, tables: 1), Changed.mark(1, tables: 9)]
        let model = SchemaHistoryModel(marks: { _ in marks }, entries: { id, _, _ in
            asked.value.append("tables \(id)")
            return ([], nil)
        }, origins: { mark, _ in
            asked.value.append("origins \(mark.id ?? 0)")
            return .notLogged
        }, routines: RoutineHistory(rows: { id, only in
            asked.value.append("routines \(id) \(only?.name ?? "all")")
            return [row]
        }))
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.detail?.routines == [row] && model.detail?.isLoading == false)
        #expect(model.detail?.routineNotes.count == 1)
        // No statement is looked up for a routine.
        #expect(asked.value == ["tables 3", "routines 3 all"] && model.detail?.origins == nil)

        asked.value = []
        model.selectedID = 2
        await model.detailLoad?.value
        #expect(asked.value == ["tables 2", "origins 2"] && model.detail?.routines.isEmpty == true)
    }

    @Test func aFilterByARoutineReadsItAlone() async {
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2)), procedure = Changed.procedure
        let asked = Shared<[String]>([])
        let table = SchemaObjectKey(database: "shop", name: "orders", kind: "table")
        let marks = [Changed.mark(3, tables: 1), Changed.mark(2, changed: 1), Changed.mark(1, tables: 9, changed: 1)]
        let model = SchemaHistoryModel(marks: { _ in marks }, entries: { id, only, _ in
            asked.value.append("tables \(id) \(only?.name ?? "all")")
            return ([], nil)
        }, routine: procedure, routines: RoutineHistory(marks: { routine in
            routine == procedure ? [Changed.mark(2, changed: 1), Changed.mark(1, changed: 1)] : []
        }, rows: { id, only in
            asked.value.append("routines \(id) \(only?.name ?? "all")")
            return [row]
        }, recorded: { [procedure] }))
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.shown.marks.map(\.id) == [2, 1] && model.shown.routine == procedure && model.selectedID == 2)
        #expect(asked.value == ["routines 2 close_month"] && model.detail?.routines == [row])
        // It changed in the time of the first record, whose tables are none.
        model.selectedID = 1
        await model.detailLoad?.value
        #expect(model.detail?.isFirstRecord == false && model.detail?.routines == [row])

        // One without a change is told from one that is not in the history.
        model.show(only: nil, routine: Changed.trigger)
        await model.marksLoad?.value
        #expect(model.shown.marks.isEmpty && !model.shown.isRecorded)

        asked.value = []
        model.show(only: table)
        await model.marksLoad?.value
        await model.detailLoad?.value
        #expect(model.shown.routine == nil && model.shown.object == table)
        #expect(asked.value == ["tables 3 orders"])
    }

    @Test func theFirstRecordHasTheRoutinesThatChangedAfterIt() async {
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2))
        let model = SchemaHistoryModel(
            marks: { _ in [Changed.mark(1, tables: 9, changed: 1)] },
            entries: { _, _, _ in
                Issue.record("its tables were not added")
                return ([], nil)
            }, routines: RoutineHistory(rows: { _, _ in [row] })
        )
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.detail?.isFirstRecord == true && model.detail?.routines == [row] && model.detail?.isLoading == false)
    }

    /// A pass over the routines comes after the tables and adds to the mark.
    @Test func aMarkThatGotRoutinesIsReadAgain() async {
        let marks = Shared([Changed.mark(2, tables: 1), Changed.mark(1, tables: 9)])
        let row = Changed.row(.added, nil, Changed.version(2))
        let model = SchemaHistoryModel(marks: { _ in marks.value }, entries: { _, _, _ in ([], nil) }, routines: RoutineHistory(
            rows: { _, _ in [row] }
        ))
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.detail?.routines.isEmpty == true)
        marks.value[0] = Changed.mark(2, tables: 1, added: 1)
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.detail?.routines == [row])
    }

    /// A card that is scrolled back is there at once.
    @Test func aTextIsComparedOnce() async throws {
        let row = Changed.row(.changed, Changed.version(1), Changed.version(2)), other = Changed.row(.changed, Changed.version(3), Changed.version(4))
        let read = Shared(0)
        let model = SchemaHistoryModel(marks: { _ in [Changed.mark(2, changed: 1)] }, entries: { _, _, _ in ([], nil) }, routines: RoutineHistory(
            rows: { _, _ in [row] },
            text: { _ in
                read.value += 1
                if read.value == 1 { throw Unreadable() }
                return .same(isMasked: false)
            }
        ))
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.knownText(of: row) == nil)
        await #expect(throws: Unreadable.self) { _ = try await model.text(of: row) }
        #expect(model.knownText(of: row) == nil)
        #expect(try await model.text(of: row) == .same(isMasked: false))
        #expect(try await model.text(of: row) == .same(isMasked: false))
        #expect(read.value == 2 && model.knownText(of: row) != nil)
        // One of a change that is no longer selected is not kept.
        _ = try await model.text(of: other)
        #expect(model.knownText(of: other) == nil)
        model.loadDetail()
        #expect(model.knownText(of: row) == nil)
    }

    private func model(of rows: [RoutineChangeRow], text: @escaping RoutineHistory.ReadText) async -> SchemaHistoryModel {
        let model = SchemaHistoryModel(marks: { _ in [Changed.mark(2, changed: rows.count)] }, entries: { _, _, _ in ([], nil) }, routines: RoutineHistory(
            rows: { _, _ in rows }, text: text
        ))
        await model.loadMarks()
        await model.detailLoad?.value
        return model
    }

    private func changes(_ count: Int) -> [RoutineChangeRow] {
        (0..<count).map { (index: Int) -> RoutineChangeRow in
            let old = Int64(2 * index + 1)
            return Changed.row(.changed, Changed.version(old), Changed.version(old + 1))
        }
    }

    /// Turning the texts off deletes them from the store, so none stays in an
    /// open window either.
    @Test func noTextStaysWhenTextsAreNotKept() async throws {
        let rows = changes(1), read = Shared(0)
        let model = await self.model(of: rows) { _ in
            read.value += 1
            return .same(isMasked: false)
        }
        _ = try await model.text(of: rows[0])
        let round = model.texts.round
        let same = model.setting
        model.setting = same
        #expect(model.knownText(of: rows[0]) != nil && model.texts.round == round)
        model.setting.keepsTexts = false
        #expect(model.knownText(of: rows[0]) == nil && model.texts.round > round)
        await model.detailLoad?.value
        #expect(model.detail?.routines == rows)
        #expect(model.detail?.routineNotes == RoutineHistoryText.notes(on: rows, gaps: [], model.setting))
        _ = try await model.text(of: rows[0])
        #expect(read.value == 2)
    }

    /// It was read before they were deleted.
    @Test func aTextThatComesAfterTextsWereTurnedOffIsNotKept() async throws {
        let rows = changes(1), shown = Shared<SchemaHistoryModel?>(nil)
        let model = await self.model(of: rows) { _ in
            shown.value?.setting.keepsTexts = false
            await shown.value?.detailLoad?.value
            return .same(isMasked: false)
        }
        shown.value = model
        _ = try await model.text(of: rows[0])
        #expect(model.detail?.routines == rows && model.knownText(of: rows[0]) == nil)
        shown.value = nil
    }

    @Test func onlyTheLastTextsAreKept() async throws {
        let rows = changes(SchemaHistoryModel.keptTexts + 1)
        let model = await self.model(of: rows) { _ in .same(isMasked: false) }
        for row in rows { _ = try await model.text(of: row) }
        #expect(model.knownText(of: rows[0]) == nil)
        #expect(model.knownText(of: rows[1]) != nil && model.knownText(of: rows[rows.count - 1]) != nil)
        #expect(model.texts.known.count == SchemaHistoryModel.keptTexts)
    }

    /// The card below the one that appears at the top is still on the screen.
    @Test func aTextThatIsAskedForAgainIsAmongTheLast() async throws {
        let rows = changes(SchemaHistoryModel.keptTexts + 1)
        let model = await self.model(of: rows) { _ in .same(isMasked: false) }
        for row in rows + [rows[1], rows[0]] { _ = try await model.text(of: row) }
        #expect(model.knownText(of: rows[0]) != nil && model.knownText(of: rows[1]) != nil && model.knownText(of: rows[2]) == nil)
        #expect(model.texts.known.count == SchemaHistoryModel.keptTexts)
    }

    /// The task of a card ends when the card is scrolled away.
    @Test func aReadingThatWasStoppedIsNoFailure() async {
        let rows = changes(1), started = Shared(false)
        let model = await self.model(of: rows) { _ in
            started.value = true
            try await Task.sleep(for: .seconds(600))
            return .same(isMasked: false)
        }
        let reading = Task { await model.readText(of: rows[0]) == nil }
        while !started.value { await Task.yield() }
        reading.cancel()
        #expect(await reading.value)
        #expect(model.knownText(of: rows[0]) == nil)
        let failing = await self.model(of: rows) { _ in throw Unreadable() }
        let failure = await failing.readText(of: rows[0])
        #expect(failure is Unreadable)
    }

    /// Which changes the history of one can hold is asked with it.
    @Test func theHistoryOfOneAsksWhyItsTextIsNotCompared() async {
        let model = SchemaHistoryModel(
            marks: { _ in [Changed.mark(1, tables: 9)] }, entries: { _, _, _ in ([], nil) }, routine: Changed.procedure,
            routines: RoutineHistory(recorded: { [Changed.procedure] }, gap: { $0 == Changed.procedure ? .encrypted : nil })
        )
        await model.loadMarks()
        #expect(model.shown.marks.isEmpty && model.shown.isRecorded && model.unrecordedText == .encrypted)
        model.show(only: nil, routine: nil)
        await model.marksLoad?.value
        #expect(model.unrecordedText == nil)
    }
}
