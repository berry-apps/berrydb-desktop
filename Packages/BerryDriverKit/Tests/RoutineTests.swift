import BerryDriverKit
import Foundation
import Testing

/// What is kept about routines, which a later version of the app can have
/// written.
struct RoutineTests {
    private static let closeMonth = RoutineID(kind: .procedure, name: "close_month", database: "app")

    private static func stored<Value: Decodable>(_ json: String, as type: Value.Type = Value.self) throws -> Value {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    @Test func aGapOfALaterVersionReadsAsUnknown() throws {
        let text: RoutineText = try Self.stored(#"{"form":"body","gap":{"asleep":{"since":3}}}"#)
        #expect(text == RoutineText(form: .body, gap: .unknown))
        let kept: RoutineText = try Self.stored(#"{"form":"statement","text":"SELECT 1","gap":{"asleep":{}}}"#)
        #expect(kept == RoutineText(text: "SELECT 1", form: .statement, gap: .unknown))
        let uses: RoutineUses = try Self.stored(#"{"uses":[],"gaps":[{"asleep":{}}]}"#)
        #expect(uses == RoutineUses(uses: [], gaps: [.unknown]))
    }

    @Test func oneUnknownGapKeepsTheOthers() throws {
        let uses: RoutineUses = try Self.stored(
            #"{"uses":[],"gaps":[{"runTimeStatement":{}},{"asleep":{"_0":"x"}},"asleep",{"failed":{"code":"2020"}}]}"#
        )
        #expect(uses.gaps == [.runTimeStatement, .unknown, .unknown, .failed(code: "2020")])
    }

    /// Two reasons with different next steps: read again, and nothing to do.
    @Test func aLockedAndAnUnsupportedTextKeepTheirReason() throws {
        for gap in [RoutineGap.locked, .notSupported] {
            let text = RoutineText(form: .statement, gap: gap)
            let read: RoutineText = try Self.stored(try Self.json(text))
            #expect(read == text)
            #expect(read.gap == gap && read.text == nil)
        }
        let uses: RoutineUses = try Self.stored(#"{"uses":[],"gaps":[{"locked":{}},{"notSupported":{}},{"asleep":{}}]}"#)
        #expect(uses.gaps == [.locked, .notSupported, .unknown])
    }

    /// The names are what stands in the stores of earlier versions.
    @Test func theStoredNamesOfGapsStay() throws {
        let gaps: [(String, RoutineGap)] = [
            (#"{"missingRight":{"_0":"TRIGGER"}}"#, .missingRight("TRIGGER")), (#"{"missingRight":{}}"#, .missingRight(nil)),
            (#"{"encrypted":{}}"#, .encrypted), (#"{"tooLong":{"bytes":7}}"#, .tooLong(bytes: 7)), (#"{"notGiven":{}}"#, .notGiven),
            (#"{"notReadYet":{}}"#, .notReadYet), (#"{"locked":{}}"#, .locked), (#"{"notSupported":{}}"#, .notSupported),
            (#"{"failed":{"code":"2020"}}"#, .failed(code: "2020")),
            (#"{"failed":{}}"#, .failed(code: nil)), (#"{"otherLanguage":{"_0":"CLR"}}"#, .otherLanguage("CLR")),
            (#"{"notKept":{}}"#, .notKept), (#"{"notMasked":{}}"#, .notMasked),
            (#"{"outsideScope":{"_0":["a","b"]}}"#, .outsideScope(["a", "b"])),
            (#"{"partOfExtension":{"_0":"postgis"}}"#, .partOfExtension("postgis")),
            (#"{"runTimeStatement":{}}"#, .runTimeStatement), (#"{"columnsNotResolved":{}}"#, .columnsNotResolved),
            (#"{"dependsOnCaller":{"_0":"orders"}}"#, .dependsOnCaller("orders")),
            (#"{"callsUnread":{"_0":{"database":"app","kind":"procedure","name":"close_month"}}}"#, .callsUnread(Self.closeMonth)),
            (#"{"unknown":{}}"#, .unknown),
        ]
        for (text, gap) in gaps {
            let read: RoutineGap = try Self.stored(text)
            let written = try Self.json(gap)
            #expect(read == gap, "\(text)")
            #expect(written == text)
        }
    }

    @Test func aUseOfAllColumnsIsStored() throws {
        let use = RoutineUse(target: .object(TableRef(database: "app", name: "orders")), action: .reads, basis: .server, allColumns: .used)
        let uses = RoutineUses(uses: [use], gaps: [])
        let read: RoutineUses = try Self.stored(try Self.json(uses))
        #expect(read == uses)
        let without: RoutineUse = try Self.stored(#"{"target":{"notFound":{"_0":"x"}},"action":"reads","basis":"server"}"#)
        #expect(without.allColumns == nil)
    }

    @Test func aTextWithoutAReasonIsNotMade() throws {
        #expect(RoutineText(form: .body).gap == .notGiven)
        #expect(RoutineText(text: "", form: .body).gap == nil)
        let read: RoutineText = try Self.stored(#"{"form":"body"}"#)
        #expect(read.gap == .notGiven)
        var taken = RoutineText(text: "SELECT 1", form: .body)
        taken.text = nil
        #expect(taken.gap == .notGiven)
        taken.gap = .notKept
        #expect(taken.gap == .notKept)
        taken.gap = nil
        #expect(taken.gap == .notGiven)
    }

    @Test func usesWithAGapAreNotReadInFull() throws {
        let use = RoutineUse(target: .object(TableRef(database: "app", name: "orders")), column: "total", action: .writes, basis: .server)
        let whole = RoutineUses(uses: [use], gaps: []), part = RoutineUses(uses: [use], gaps: [.runTimeStatement])
        #expect(whole.isReadInFull)
        #expect(!part.isReadInFull)
        let kept: RoutineUses = try Self.stored(try Self.json(part))
        #expect(kept == part)
        #expect(throws: DecodingError.self) { try Self.stored(#"{"uses":[]}"#, as: RoutineUses.self) }
    }

    @Test func anIDKeepsNoCatalog() throws {
        let plain = RoutineID(kind: .trigger, name: "audit", database: "app", table: TableRef(database: "app", name: "orders"))
        let listed = RoutineID(
            kind: .trigger, name: "audit", database: "app", table: TableRef(database: "app", name: "orders", catalog: "shop")
        )
        #expect(listed == plain)
        #expect(listed.table?.catalog == nil)
        let read: RoutineID = try Self.stored(
            #"{"kind":"trigger","name":"audit","database":"app","table":{"database":"app","name":"orders","catalog":"shop"}}"#
        )
        #expect(read == plain)
    }

    @Test func theOrderOfEventsDoesNotMatter() throws {
        let one = RoutineFacts(settings: [], timing: "AFTER", events: [.delete, .insert, .delete])
        var other = RoutineFacts(settings: [], timing: "AFTER", events: [.insert, .delete])
        #expect(one == other)
        let texts = [try Self.json(one), try Self.json(other)]
        #expect(texts[0] == texts[1])
        other.events = [.update, .insert, .update]
        #expect(other.events == [.insert, .update])
    }

    /// Who found the name decides, and not what is done with it.
    @Test func everyUseHasOneEvidence() {
        let day = Date(timeIntervalSinceReferenceDate: 60), orders = TableRef(database: "app", name: "orders")
        let targets: [RoutineUse.Target] = [
            .object(orders), .routine(Self.closeMonth), .elsewhere("crm.orders"), .notFound("orders_old"), .temporary("#work"), .oneOf([orders]),
        ]
        for target in targets {
            for action in [RoutineUse.Action.reads, .writes, .calls, .uses, .named] {
                let server = RoutineUse(target: target, action: action, basis: .server)
                #expect(server.evidence(readAt: day) == Evidence(count: .exact, source: .catalog, readAt: day), "\(server)")
                let text = RoutineUse(target: target, column: "total", action: action, basis: .text)
                #expect(text.evidence(readAt: day) == Evidence(count: .estimate, source: .definitionText, readAt: day), "\(text)")
                #expect(text.evidence(readAt: nil).readAt == nil)
            }
        }
    }

    @Test func aDescriptionShowsNoText() {
        let secret = "hunter2"
        let text = RoutineText(text: "SET @pwd = '\(secret)'", form: .body)
        let account = RoutineFacts.RunsAs.account(secret)
        let facts = RoutineFacts(signature: "(p text DEFAULT '\(secret)')", runsAs: account, settings: ["app.key=\(secret)"], events: [])
        let written = [RoutineUse.Target.elsewhere(secret), .notFound(secret), .temporary(secret)]
        let uses = written.map { RoutineUse(target: $0, column: secret, action: .reads, basis: .text, synonym: secret) }
        let values: [Any] = [
            text, account, RoutineFacts.RunsAs.owner(secret), facts, written, uses, RoutineUses(uses: uses, gaps: []),
            RoutineEntry(id: Self.closeMonth, facts: facts, isRebuilt: false), [Self.closeMonth: text], Optional(text) as Any,
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            for shown in [String(describing: value), String(reflecting: value), dumped] {
                #expect(!shown.contains(secret), "\(shown)")
            }
        }
        let call = RoutineUse(target: .routine(Self.closeMonth), action: .calls, basis: .server)
        #expect("\(call)" == "calls procedure close_month")
    }
}
