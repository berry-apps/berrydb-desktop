import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The routines of one catalog as the screen lists them.
///
/// Made once for a catalog and off the main actor: a list of thousands is
/// sorted, and each name is folded for the search. Each question to it goes
/// through all rows, so it is asked off the main actor too.
struct RoutineList: Sendable {
    struct Row: Sendable, Identifiable {
        let id: RoutineID
        /// With its schema.
        let name: String
        /// The table of a trigger.
        let table: String?
        /// The tables and views it is known to write to, and to read.
        let writes: Int, reads: Int
        /// How these two numbers are known. `notChecked` when they say nothing.
        let mark: EvidenceMark
        let gaps: [RoutineGap]
        /// Why there is no text. Nil also for one that was read and is not
        /// kept.
        let unread: RoutineGap?
        /// Whether there is a text that can be searched.
        let hasText: Bool
        let isDisabled: Bool
        /// The account it runs as when the definition names one. Empty when
        /// the name is not known.
        let account: String?
        fileprivate let words: [SearchText]

        var isReadInFull: Bool { gaps.isEmpty }
        var buildsStatements: Bool { gaps.contains(.runTimeStatement) }

        init(_ routine: RoutineInfo) {
            let entry = routine.entry
            id = entry.id
            name = RoutinesText.name(of: id)
            table = id.table.map { RoutinesText.name(of: $0) }
            func used(_ action: RoutineUse.Action) -> [RoutineUse] {
                routine.uses.uses.filter { if case .object = $0.target { $0.action == action } else { false } }
            }
            let written = used(.writes), read = used(.reads)
            writes = Set(written.map(\.target)).count
            reads = Set(read.map(\.target)).count
            gaps = routine.uses.gaps
            unread = entry.gap == .notKept ? nil : entry.gap
            hasText = entry.gap == nil
            let marks = (written + read).map { $0.evidence(readAt: nil).mark }
            // Without a text nothing was looked for, and what a server names
            // is only what it knows.
            mark = marks.isEmpty ? (unread == nil ? .estimated : .notChecked) : marks.contains(.estimated) ? .estimated : .measured
            isDisabled = entry.facts.isDisabled == true
            account = if case .account(let name)? = entry.facts.runsAs { name } else { nil }
            words = [SearchText(id.name), SearchText(name)]
        }
    }

    enum Filter: Hashable, Sendable {
        case all, buildsStatements, textNotRead
        case using(TableRef)
    }

    enum Order: Hashable, Sendable, CaseIterable { case tablesWritten, name }

    /// What was found about one table.
    struct TableUse: Sendable {
        let found: Set<RoutineID>
        /// The view by which a routine uses the table that does not use it
        /// itself.
        let through: [RoutineID: String]
        /// How many can use the table unseen.
        let canBeMissing: Int
        let searched: Int
    }

    let readAt: Date
    /// Why some can be missing from the list.
    let listGaps: [RoutineGap]
    /// How many build a statement while they run.
    let building: Int
    /// How many have no text because it could not be read.
    let unread: Int
    /// Those of which the server can tell more that was not read yet.
    let withoutDetails: [RoutineID]
    private let catalog: RoutineCatalog
    private let byName: [Row]
    private let byWrites: [Row]

    var count: Int { byName.count }

    init(_ catalog: RoutineCatalog) {
        self.catalog = catalog
        (readAt, listGaps) = (catalog.readAt, catalog.listGaps)
        let rows = catalog.routines.map(Row.init)
        byName = rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // Those with as many tables stay in the order of their names.
        byWrites = Dictionary(grouping: byName, by: \.writes).sorted { $0.key > $1.key }.flatMap(\.value)
        building = rows.count(where: \.buildsStatements)
        unread = rows.count(where: { $0.unread != nil })
        withoutDetails = catalog.detailsNotRead
    }

    /// What passes a filter.
    struct Selection: Sendable {
        /// Nil for all.
        let ids: Set<RoutineID>?
        let passing: Int
        /// How many of these have a text that can be searched.
        let texts: Int
        /// Those with the typed words in their name.
        let named: [Row]
    }

    /// - Parameter use: that of the table of the filter, where it has one.
    func rows(_ filter: Filter, _ order: Order, typed: String, use: TableUse?) -> Selection {
        let all = order == .name ? byName : byWrites
        let passing: [Row] = switch filter {
        case .all: all
        case .buildsStatements: all.filter(\.buildsStatements)
        case .textNotRead: all.filter { $0.unread != nil }
        case .using: all.filter { use?.found.contains($0.id) == true }
        }
        return Selection(
            ids: filter == .all ? nil : Set(passing.map(\.id)), passing: passing.count, texts: passing.count(where: \.hasText),
            named: passing.found(by: typed, in: \.words)
        )
    }

    func use(of table: TableRef) -> TableUse {
        let use = catalog.using(table)
        // A trigger of the table belongs to it also when it does not name it.
        let direct = Set((use.writes + use.reads + use.uses + use.named + use.triggers).map(\.id))
        var through: [RoutineID: String] = [:]
        for (view, routine) in use.throughViewsAlone { through[routine.id] = RoutinesText.name(of: view) }
        return TableUse(
            found: direct.union(through.keys), through: through, canBeMissing: use.canBeMissing.count, searched: use.searched
        )
    }
}
