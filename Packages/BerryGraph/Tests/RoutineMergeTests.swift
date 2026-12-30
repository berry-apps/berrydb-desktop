import BerryDriverKit
import Testing

@testable import BerryGraph

@Suite("Joining what the server and the text say")
struct RoutineMergeTests {
    static let orders = RoutineUse.Target.object(TableRef(database: "dbo", name: "orders"))
    static let items = RoutineUse.Target.object(TableRef(database: "dbo", name: "items"))

    static func server(_ target: RoutineUse.Target, _ action: RoutineUse.Action, column: String? = nil, synonym: String? = nil) -> RoutineUse {
        RoutineUse(target: target, column: column, action: action, basis: .server, synonym: synonym)
    }

    static func text(_ target: RoutineUse.Target, _ action: RoutineUse.Action) -> RoutineUse {
        RoutineUse(target: target, action: action, basis: .text)
    }

    static func routine(_ name: String, _ kind: RoutineID.Kind = .procedure) -> RoutineID { RoutineID(kind: kind, name: name, database: "dbo") }

    static func uses(_ uses: [RoutineUse], _ gaps: [RoutineGap] = []) -> RoutineUses { RoutineUses(uses: uses, gaps: gaps) }

    @Test func theServerWinsOverTheText() {
        let server = Self.uses([Self.server(Self.orders, .writes), Self.server(Self.orders, .writes, column: "total")])
        let text = Self.uses([Self.text(Self.orders, .reads), Self.text(Self.orders, .named), Self.text(Self.items, .reads)])

        let joined = RoutineMerge.joined(server: server, text: text, lacksDetails: false)

        let expected = server.uses + [Self.text(Self.items, .reads)]
        #expect(joined.uses == expected)
        #expect(joined.isReadInFull)
    }

    @Test func theTextSaysHowWhatTheServerOnlyNamesIsUsed() {
        let server = Self.uses([Self.server(Self.orders, .uses), Self.server(Self.items, .uses)])
        let text = Self.uses([Self.text(Self.orders, .writes), Self.text(Self.orders, .reads), Self.text(Self.items, .named)])

        let joined = RoutineMerge.joined(server: server, text: text, lacksDetails: false)

        let expected = server.uses + [Self.text(Self.orders, .writes), Self.text(Self.orders, .reads)]
        #expect(joined.uses == expected)
    }

    /// `SELECT COUNT(*) FROM dbo.orders; TRUNCATE TABLE dbo.orders`. The
    /// server has no sign for the second one.
    @Test func aWriteThatTheServerDoesNotNameIsAdded() {
        let server = Self.uses([Self.server(Self.orders, .reads), Self.server(Self.orders, .reads, column: "id")])
        let text = Self.uses([Self.text(Self.orders, .reads), Self.text(Self.orders, .writes)])
        let expected = server.uses + [Self.text(Self.orders, .writes)]
        #expect(RoutineMerge.joined(server: server, text: text, lacksDetails: false).uses == expected)

        // The same when the details come later.
        let first = RoutineMerge.joined(server: Self.uses([Self.server(Self.orders, .uses)]), text: text, lacksDetails: true)
        let detailed = RoutineMerge.adding(details: server, to: first, isScanned: true)
        #expect(detailed.uses == expected)
        // Only the text adds one, and not an earlier answer of the server.
        let before = Self.uses([Self.server(Self.orders, .writes)])
        #expect(RoutineMerge.adding(details: server, to: before, isScanned: true).uses == server.uses)
    }

    @Test func aSynonymOfTheTextIsTheTableOfTheServer() {
        let server = Self.uses([Self.server(Self.orders, .uses, synonym: "dbo.sales_orders")])
        let text = Self.uses([Self.text(.notFound("Sales_Orders"), .writes), Self.text(.notFound("orders_old"), .reads)])

        let joined = RoutineMerge.joined(server: server, text: text, lacksDetails: false)

        #expect(joined.uses.count == 3)
        #expect(joined.uses[1] == RoutineUse(target: Self.orders, action: .writes, basis: .text, synonym: "dbo.sales_orders"))
        #expect(joined.uses[2] == Self.text(.notFound("orders_old"), .reads))
    }

    @Test func oneOfSeveralIsTheOneThatTheServerFound() {
        let several = RoutineUse.Target.oneOf([TableRef(database: "app", name: "orders"), TableRef(database: "dbo", name: "orders")])
        let joined = RoutineMerge.joined(
            server: Self.uses([Self.server(Self.orders, .reads)]), text: Self.uses([Self.text(several, .reads)]), lacksDetails: false
        )
        #expect(joined.uses == [Self.server(Self.orders, .reads)])
    }

    /// The server follows no statement that is built while the routine runs.
    @Test func runTimeSQLStaysWhenTheServerListsReferences() {
        let joined = RoutineMerge.joined(
            server: Self.uses([Self.server(Self.orders, .reads)]), text: Self.uses([], [.runTimeStatement]), lacksDetails: false
        )
        #expect(joined.gaps == [.runTimeStatement])
    }

    @Test func onlyATextThatWasReadToItsEndEndsAGap() {
        let server = Self.uses([Self.server(Self.orders, .uses)], [.notReadYet, .notGiven, .columnsNotResolved])
        #expect(RoutineMerge.joined(server: server, text: Self.uses([]), lacksDetails: false).gaps == [.columnsNotResolved])
        #expect(RoutineMerge.joined(server: server, text: nil, lacksDetails: false).gaps == server.gaps)
        let cut = RoutineMerge.joined(server: server, text: Self.uses([], [.notGiven]), lacksDetails: false)
        #expect(cut.gaps == server.gaps)
    }

    @Test func aRoutineWithoutItsDetailsIsNotReadInFull() {
        let joined = RoutineMerge.joined(server: Self.uses([]), text: Self.uses([]), lacksDetails: true)
        #expect(joined.gaps == [.notReadYet])
    }

    /// The rows of a first answer that the text explained are there again when
    /// the details come.
    @Test func detailsReplaceWhatTheServerSaidBefore() {
        let first = RoutineMerge.joined(
            server: Self.uses([Self.server(Self.orders, .uses), Self.server(Self.items, .uses)]),
            text: Self.uses([Self.text(Self.orders, .reads), Self.text(.temporary("#work"), .writes)], [.runTimeStatement]), lacksDetails: true
        )
        let details = Self.uses([Self.server(Self.orders, .reads), Self.server(Self.orders, .reads, column: "id")])

        let joined = RoutineMerge.adding(details: details, to: first, isScanned: true)

        // The first answer is of the same server, so what it names stays.
        let expected = details.uses + [Self.server(Self.items, .uses), Self.text(.temporary("#work"), .writes)]
        #expect(joined.uses == expected)
        #expect(joined.gaps == [.runTimeStatement])
    }

    @Test func aUseOfAllColumnsIsKeptBesideNewDetails() {
        let all = RoutineUse(target: Self.orders, action: .reads, basis: .server, allColumns: .used)
        let joined = RoutineMerge.adding(details: Self.uses([Self.server(Self.items, .reads)]), to: Self.uses([all]), isScanned: true)
        #expect(joined.uses == [Self.server(Self.items, .reads), all])
    }

    /// Behind a lock it is not known that a name leads to nothing.
    @Test func detailsBehindALockSayNothingAboutWhatIsMissing() {
        let first = Self.uses([Self.server(Self.orders, .uses)], [.notReadYet])
        let details = Self.uses([Self.server(.notFound("dbo.items"), .reads), Self.server(Self.orders, .reads)], [.locked])

        let joined = RoutineMerge.adding(details: details, to: first, isScanned: true)

        #expect(joined.uses == [Self.server(Self.orders, .reads)])
        #expect(Set(joined.gaps) == [.locked, .notReadYet])
        let before = RoutineMerge.joined(server: details, text: nil, lacksDetails: false)
        #expect(before.uses == [Self.server(Self.orders, .reads)])
    }

    @Test func aCallerOfAnUnreadRoutineIsNotReadInFull() {
        let month = Self.routine("close_month"), day = Self.routine("close_day"), hidden = Self.routine("hidden"), other = Self.routine("other")
        let spread = RoutineMerge.spreading([
            (month, Self.uses([Self.text(.routine(day), .calls)])),
            (day, Self.uses([Self.text(.routine(hidden), .calls), Self.text(.routine(other), .calls)])),
            (hidden, Self.uses([], [.encrypted])),
            (other, Self.uses([Self.text(Self.orders, .reads)])),
        ])
        #expect(spread[month]?.gaps == [.callsUnread(day)])
        #expect(spread[day]?.gaps == [.callsUnread(hidden)])
        #expect(spread[hidden]?.gaps == [.encrypted])
        #expect(spread[other]?.isReadInFull == true)
    }

    @Test func aCycleOfCallsEnds() {
        let one = Self.routine("one"), two = Self.routine("two"), hidden = Self.routine("hidden")
        let cycle: [(RoutineID, RoutineUses)] = [
            (one, Self.uses([Self.text(.routine(two), .calls), Self.text(.routine(one), .calls)])),
            (two, Self.uses([Self.text(.routine(one), .calls)])),
        ]
        let read = RoutineMerge.spreading(cycle)
        #expect(read[one]?.isReadInFull == true && read[two]?.isReadInFull == true)

        let two2 = Self.uses([Self.text(.routine(one), .calls), Self.text(.routine(hidden), .calls)])
        let unread = RoutineMerge.spreading([cycle[0], (two, two2), (hidden, Self.uses([], [.notGiven]))])
        #expect(unread[one]?.gaps == [.callsUnread(two)])
        #expect(unread[two]?.gaps == [.callsUnread(one), .callsUnread(hidden)])
    }

    @Test func aStoredResultKeepsTheFormerName() throws {
        let uses = Self.uses([Self.text(Self.orders, .reads)], [.runTimeStatement])
        let json = try StoredRoutineUses(uses, hasFormerName: true).json()
        let read = try #require(StoredRoutineUses(json: json))
        #expect(read.uses == uses)
        #expect(read.hasFormerName)
        #expect(try StoredRoutineUses(uses, hasFormerName: false).json().contains("former") == false)
        #expect(StoredRoutineUses(json: "{}") == nil)
    }

    @Test func aTextCanHaveTheNameBeforeARename() {
        let id = Self.routine("p")
        #expect(RoutineMerge.hasFormerName("CREATE PROC [dbo].[old]] name] AS SELECT 1", of: id, driver: .sqlserver))
        #expect(!RoutineMerge.hasFormerName("create   procedure dbo.P as select 1", of: id, driver: .sqlserver))
        let numbered = Self.routine("load#1")
        #expect(!RoutineMerge.hasFormerName("CREATE PROC load#1 AS SELECT 1", of: numbered, driver: .sqlserver))
        #expect(!RoutineMerge.hasFormerName("CREATE PROCEDURE `old`() SELECT 1", of: id, driver: .mysql))
        #expect(!RoutineMerge.hasFormerName("SELECT 1", of: id, driver: .sqlserver))
    }
}
