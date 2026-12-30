import BerryDriverKit
import BerryGraph
import Foundation

@testable import BerryUI

/// Functions, procedures and triggers for tests of the screen that lists them.
enum ListedRoutines {
    static let readAt = Date(timeIntervalSince1970: 1_797_000_000)

    static func table(_ name: String) -> TableRef { TableRef(database: "shop", name: name) }

    static func id(_ name: String, _ kind: RoutineID.Kind = .procedure, on table: String? = nil) -> RoutineID {
        RoutineID(kind: kind, name: name, database: "shop", table: table.map(Self.table))
    }

    /// - Parameters:
    ///   - gaps: why some of what it uses can be missing.
    ///   - unread: why its text is.
    static func routine(
        _ id: RoutineID, writes: [String] = [], reads: [String] = [], basis: RoutineUse.Basis = .text, gaps: [RoutineGap] = [],
        unread: RoutineGap? = nil, isDisabled: Bool? = nil, runsAs: RoutineFacts.RunsAs? = nil
    ) -> RoutineInfo {
        func uses(_ names: [String], _ action: RoutineUse.Action) -> [RoutineUse] {
            names.map { RoutineUse(target: .object(table($0)), action: action, basis: basis) }
        }
        return info(
            id, uses(writes, .writes) + uses(reads, .reads), gaps: gaps, unread: unread,
            facts: RoutineFacts(runsAs: runsAs, settings: [], events: [], isDisabled: isDisabled)
        )
    }

    /// With all that a page shows of a routine.
    static func info(
        _ id: RoutineID, _ uses: [RoutineUse] = [], gaps: [RoutineGap] = [], unread: RoutineGap? = nil, text: String? = nil,
        changedAt: Date? = nil, facts: RoutineFacts = RoutineFacts(settings: [], events: []), callers: [RoutineCaller] = [],
        hasFormerName: Bool = false
    ) -> RoutineInfo {
        RoutineInfo(
            entry: RoutineEntry(id: id, facts: facts, changedAt: changedAt, isRebuilt: false, gap: unread),
            text: text.map { RoutineText(text: $0, form: .statement) },
            uses: RoutineUses(uses: uses, gaps: gaps + (unread.map { [$0] } ?? [])), callers: callers, hasFormerNameInText: hasFormerName
        )
    }

    static func catalog(_ routines: [RoutineInfo], listGaps: [RoutineGap] = [], views: [ViewSources] = []) -> RoutineCatalog {
        RoutineCatalog(routines: routines, listGaps: listGaps, readAt: readAt, viewSources: views)
    }

    /// Two write to `orders`, and one of these builds a statement while it
    /// runs. One uses it by a view, and the text of one could not be read.
    static let shop: [RoutineInfo] = [
        routine(id("add_customer"), writes: ["customers"]),
        routine(id("close_month"), writes: ["orders", "bills", "audit_log"], reads: ["customers"], gaps: [.runTimeStatement]),
        routine(id("daily_mail"), reads: ["open_orders"]),
        routine(id("sealed"), unread: .encrypted),
        routine(id("sync_orders", .trigger, on: "orders"), writes: ["orders", "audit_log"], basis: .server, isDisabled: true),
    ]
    static let views = [ViewSources(view: table("open_orders"), sources: [table("orders")])]

    static let owner = "billing_owner"

    /// As the server has it now, with a use of each kind and the account that
    /// it runs as.
    static let closeMonth = info(
        id("close_month"), [
            RoutineUse(target: .object(table("orders")), action: .writes, basis: .text),
            RoutineUse(target: .object(table("audit_log")), column: "at", action: .writes, basis: .server),
            RoutineUse(target: .object(table("audit_log")), column: "note", action: .writes, basis: .server),
            RoutineUse(target: .object(table("customers")), action: .reads, basis: .server),
            RoutineUse(target: .elsewhere("archive.shop.orders"), action: .reads, basis: .text),
            RoutineUse(target: .notFound("new_rows"), action: .reads, basis: .text),
            RoutineUse(target: .routine(id("send_mail")), action: .calls, basis: .text),
            RoutineUse(target: .oneOf([table("rates"), TableRef(database: "app", name: "rates")]), action: .named, basis: .text),
        ], gaps: [.runTimeStatement], facts: RoutineFacts(language: "plpgsql", runsAs: .owner(owner), settings: ["search_path=shop"], events: [])
    )

    /// What is stored beside `closeMonth`.
    static var recorded: RecordedRoutine {
        var recorded = RecordedRoutine()
        recorded.callers = [closeMonth.id: [
            .init(caller: .routine(id("run_jobs")), basis: .server), .init(caller: .view(table("open_orders")), basis: .text),
        ]]
        recorded.unread = [id("send_mail")]
        recorded.searched = 412
        return recorded
    }

    /// As many as a large database has, of all kinds and with each gap that is
    /// frequent.
    static func many(_ count: Int) -> [RoutineInfo] {
        (0..<count).map { number in
            let name = "\(["import", "close", "report", "sync"][number % 4])_\(["orders", "bills", "customers"][number % 3])_\(number)"
            let writes = (0..<(number % 5)).map { "table_\((number + $0) % 900)" }, reads = (0..<(number % 7)).map { "table_\((number * 3 + $0) % 900)" }
            let kind = RoutineID.Kind.allCases[number % 4]
            let gaps: [RoutineGap] = number % 11 == 0 ? [.runTimeStatement] : number % 13 == 0 ? [.notReadYet] : []
            return routine(
                id(name, kind, on: kind == .trigger ? "table_\(number % 900)" : nil), writes: writes, reads: reads,
                basis: number.isMultiple(of: 2) ? .server : .text, gaps: gaps, unread: number % 97 == 0 ? .locked : nil,
                isDisabled: kind == .trigger && number % 10 == 3
            )
        }
    }
}
