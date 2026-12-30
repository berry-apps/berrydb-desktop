import BerryCore
import BerryDriverKit
import Foundation

/// A routine, what it uses and who calls it.
public struct RoutineInfo: Sendable, Identifiable {
    /// Its `gap` is why the last reading gave no text.
    public let entry: RoutineEntry
    /// Masked. Nil when it was not read or is not kept, and in a catalog of
    /// the store, which leaves the texts out.
    public let text: RoutineText?
    public let uses: RoutineUses
    /// Routines and views that call it, or can call it where several have its
    /// name. A default, a constraint or a job can call it too, and those are
    /// not looked for.
    public let callers: [RoutineCaller]
    public let hasFormerNameInText: Bool

    public var id: RoutineID { entry.id }

    public init(
        entry: RoutineEntry, text: RoutineText? = nil, uses: RoutineUses, callers: [RoutineCaller], hasFormerNameInText: Bool
    ) {
        self.entry = entry
        self.text = text
        self.uses = uses
        self.callers = callers
        self.hasFormerNameInText = hasFormerNameInText
    }

    /// Whether its text was read and is in a language that is understood. Of
    /// any other routine nothing can be found but what the server names.
    var isSearched: Bool {
        let isOther = uses.gaps.contains { if case .otherLanguage = $0 { true } else { false } }
        return !isOther && (entry.gap == nil || entry.gap == .notKept)
    }

    /// Whether the text was read, and the server can still tell more about it.
    var lacksDetails: Bool { isSearched && uses.gaps.contains { $0 == .notReadYet || RoutineMerge.canPass($0) } }
    /// Not when only its details are missing: they hide no table, since the
    /// text names those it has.
    public var isReadInFull: Bool { !uses.gaps.contains { $0 != .notReadYet || !lacksDetails } }
    var waitsForDetails: Bool { isSearched && uses.gaps.contains(.notReadYet) }
}

public enum RoutineCaller: Sendable, Hashable {
    case routine(RoutineID)
    case view(TableRef)
}

/// The routines of a database from one reading, or from the store.
public struct RoutineCatalog: Sendable {
    public let routines: [RoutineInfo]
    /// Why some can be missing from `routines`. In a catalog of the store
    /// `outsideScope` has names only when nobody chose the schemas.
    public let listGaps: [RoutineGap]
    public let readAt: Date
    /// What each view reads.
    public let viewSources: [ViewSources]
    /// The views in `viewSources` whose sources were found in the text of the
    /// view, because the server does not tell them.
    public let viewsReadFromText: Set<TableRef>
    private let index: Index

    public init(
        routines: [RoutineInfo], listGaps: [RoutineGap], readAt: Date, viewSources: [ViewSources] = [], viewsReadFromText: Set<TableRef> = []
    ) {
        self.routines = routines
        self.listGaps = listGaps
        self.readAt = readAt
        self.viewSources = viewSources
        self.viewsReadFromText = viewsReadFromText
        index = Index(routines: routines, viewSources: viewSources)
    }

    public var notReadInFull: Int { routines.filter { !$0.uses.isReadInFull }.count }

    /// How many were read. Every sentence about what was found names it.
    public var searched: Int { index.searched }

    /// Those that can use a table or call a routine unseen.
    public var canHideUses: [RoutineID] { index.hiding }

    /// Those of which the server can tell more than was asked for yet.
    public var withoutDetails: [RoutineID] { routines.filter(\.lacksDetails).map(\.id) }

    /// Those of `withoutDetails` whose details were not read yet, so that one
    /// statement for each can give them. Where the server refused them or
    /// failed, only a new reading asks again.
    public var detailsNotRead: [RoutineID] { routines.filter(\.waitsForDetails).map(\.id) }

    /// What was found about one table or view. It never means that nothing
    /// else uses it.
    public struct TableUse: Sendable {
        /// A routine that also reads the table is in `reads` too. One in
        /// `uses` or `named` is in no other list.
        public let writes: [RoutineInfo]
        public let reads: [RoutineInfo]
        public let uses: [RoutineInfo]
        /// The name stands in the text, or means one of several tables.
        public let named: [RoutineInfo]
        /// Routines that use a view which reads the table, itself or through
        /// other views. One that also uses the table is here too, and one that
        /// uses several views is below each; see `throughViewsAlone`.
        public let through: [(view: TableRef, routines: [RoutineInfo])]
        /// The triggers of this table that are in none of the lists above: a
        /// change of its rows runs them, whatever they use.
        public let triggers: [RoutineInfo]
        /// The other tables that a trigger of this table, or a trigger in one
        /// of the lists above, writes to, itself or by the function it calls.
        public let alsoWrites: [RoutineID: [TableRef]]
        /// Those with a gap, which can use it unseen, and are in none of the
        /// lists above but `triggers`. One that only calls such a routine is
        /// not among them.
        public let canBeMissing: [RoutineID]
        public let listGaps: [RoutineGap]
        /// How many were read. Every sentence about what was found names it.
        public let searched: Int
        /// That of the catalog. What was made or changed since is not here.
        public let readAt: Date

        public init(
            writes: [RoutineInfo], reads: [RoutineInfo], uses: [RoutineInfo], named: [RoutineInfo],
            through: [(view: TableRef, routines: [RoutineInfo])], triggers: [RoutineInfo] = [], alsoWrites: [RoutineID: [TableRef]],
            canBeMissing: [RoutineID], listGaps: [RoutineGap], searched: Int, readAt: Date
        ) {
            self.writes = writes
            self.reads = reads
            self.uses = uses
            self.named = named
            self.through = through
            self.triggers = triggers
            self.alsoWrites = alsoWrites
            self.canBeMissing = canBeMissing
            self.listGaps = listGaps
            self.searched = searched
            self.readAt = readAt
        }

        /// The routines that use the table by a view and in no other way, each
        /// once and with the view that is nearest to the table.
        public var throughViewsAlone: [(view: TableRef, routine: RoutineInfo)] {
            var told = Set((writes + reads + uses + named).map(\.id))
            var found: [(view: TableRef, routine: RoutineInfo)] = []
            for (view, routines) in through {
                for routine in routines where told.insert(routine.id).inserted { found.append((view, routine)) }
            }
            return found
        }
    }

    /// Compares database and name: a view of the catalog and one of the store
    /// differ in `catalog`.
    public func using(_ table: TableRef) -> TableUse {
        let wanted = ObjectKey(table), users = index.users[wanted] ?? []
        func list(_ isListed: (Set<RoutineUse.Action>) -> Bool) -> [RoutineInfo] {
            users.filter { isListed($0.actions) }.map { routines[$0.place] }
        }

        let through = index.views(reading: wanted).compactMap { view -> (view: TableRef, routines: [RoutineInfo])? in
            index.users[ObjectKey(view)].map { found in (view, found.map { routines[$0.place] }) }
        }
        let isFound = Set(users.map { routines[$0.place].id }).union(through.flatMap { $0.routines.map(\.id) })

        var alsoWrites: [RoutineID: [TableRef]] = [:]
        for place in Set(users.map(\.place)).union(index.triggers[wanted] ?? []) where routines[place].id.kind == .trigger {
            let routine = routines[place]
            let called = RoutineMerge.called(by: routine.uses).compactMap { index.places[$0].map { routines[$0] } }
            var seen: Set<ObjectKey> = [wanted]
            let others = ([routine] + called).flatMap { Self.written(by: $0.uses) }.filter { seen.insert(ObjectKey($0)).inserted }
            if !others.isEmpty { alsoWrites[routine.id] = others }
        }

        return TableUse(
            writes: list { $0.contains(.writes) }, reads: list { $0.contains(.reads) },
            uses: list { $0.contains(.uses) && $0.isDisjoint(with: [.writes, .reads]) },
            named: list { $0 == [.named] },
            through: through, triggers: (index.triggers[wanted] ?? []).map { routines[$0] }.filter { !isFound.contains($0.id) },
            alsoWrites: alsoWrites, canBeMissing: index.hiding.filter { !isFound.contains($0) },
            listGaps: listGaps, searched: index.searched, readAt: readAt
        )
    }

    /// What `using(_:)` looks up. A page of a table asks for it, and to go
    /// through all uses each time would take as long as there are routines
    /// times views that read the table.
    private struct Index: Sendable {
        /// The routines that use a table, by their place in `routines` and in
        /// its order.
        private(set) var users: [ObjectKey: [(place: Int, actions: Set<RoutineUse.Action>)]] = [:]
        /// The triggers of a table, by their place.
        private(set) var triggers: [ObjectKey: [Int]] = [:]
        private(set) var places: [RoutineID: Int] = [:]
        /// Those that can use a table unseen.
        private(set) var hiding: [RoutineID] = []
        private(set) var searched = 0
        /// The views that read a table or a view themselves.
        private var readers: [ObjectKey: [TableRef]] = [:]

        init(routines: [RoutineInfo], viewSources: [ViewSources]) {
            for (place, routine) in routines.enumerated() {
                if places[routine.id] == nil { places[routine.id] = place }
                for (table, actions) in RoutineCatalog.actions(of: routine.uses) { users[table, default: []].append((place, actions)) }
                if routine.id.kind == .trigger, let table = routine.id.table { triggers[ObjectKey(table), default: []].append(place) }
                if RoutineCatalog.canHideAUse(routine) { hiding.append(routine.id) }
                if routine.isSearched { searched += 1 }
            }
            for entry in viewSources {
                for source in Set(entry.sources.map(ObjectKey.init)) { readers[source, default: []].append(entry.view) }
            }
        }

        /// The views that read `table`, the nearest first, each once.
        func views(reading table: ObjectKey) -> [TableRef] {
            var seen: Set<ObjectKey> = [table], found: [TableRef] = [], next = 0
            var waiting = [table]
            while next < waiting.count {
                for view in readers[waiting[next]] ?? [] where seen.insert(ObjectKey(view)).inserted {
                    found.append(view)
                    waiting.append(ObjectKey(view))
                }
                next += 1
            }
            return found
        }
    }

    /// What is done with each table. `named` is there only alone, or beside
    /// nothing that says more.
    private static func actions(of uses: RoutineUses) -> [ObjectKey: Set<RoutineUse.Action>] {
        var actions: [ObjectKey: Set<RoutineUse.Action>] = [:]
        for use in uses.uses {
            switch use.target {
            case .object(let table): actions[ObjectKey(table), default: []].insert(use.action == .calls ? .uses : use.action)
            case .oneOf(let several): for table in several { actions[ObjectKey(table), default: []].insert(.named) }
            default: break
            }
        }
        return actions.mapValues { $0.count > 1 ? $0.subtracting([.named]) : $0 }
    }

    private static func written(by uses: RoutineUses) -> [TableRef] {
        uses.uses.compactMap { use in
            guard use.action == .writes, case .object(let table) = use.target else { return nil }
            return table
        }
    }

    /// Details that are missing hide no table: the text names those it has.
    private static func canHideAUse(_ routine: RoutineInfo) -> Bool {
        routine.uses.gaps.contains { gap in
            switch gap {
            case .callsUnread: false
            case .notReadYet: !routine.lacksDetails
            default: true
            }
        }
    }

    /// How far a reading is.
    public enum Step: Sendable, Equatable {
        case listing
        case texts(done: Int, total: Int)
        case details(done: Int, total: Int)
    }
}

extension ObjectKey {
    init(_ table: TableRef) { self.init(database: table.database, name: table.name) }
}

// MARK: - Putting one together

extension RoutineCatalog {
    /// What a reading or the store knows about one routine.
    struct Part {
        var entry: RoutineEntry
        var text: RoutineText?
        /// Nil while neither the server nor the text was asked.
        var uses: RoutineUses?
        var hasFormerName = false
    }

    init(parts: [Part], views: RoutineViews, listGaps: [RoutineGap], readAt: Date) {
        let uses = RoutineMerge.spreading(parts.map { part -> (id: RoutineID, uses: RoutineUses) in
            // A text that was read and is not kept leaves no hole.
            let reason = part.entry.gap == .notKept ? nil : part.entry.gap
            guard var uses = part.uses else { return (part.entry.id, RoutineUses(uses: [], gaps: [reason ?? .notReadYet])) }
            uses.gaps = RoutineMerge.union(uses.gaps, reason.map { [$0] } ?? [])
            return (part.entry.id, uses)
        })
        var callers: [RoutineID: [RoutineCaller]] = [:]
        for part in parts {
            for called in part.uses.map(RoutineMerge.called) ?? [] where called != part.entry.id {
                callers[called, default: []].append(.routine(part.entry.id))
            }
        }
        for (view, called) in views.calls {
            for id in called { callers[id, default: []].append(.view(view)) }
        }
        self.init(
            routines: parts.map { part in
                RoutineInfo(
                    entry: part.entry, text: part.text, uses: uses[part.entry.id] ?? RoutineUses(uses: [], gaps: [.notReadYet]),
                    callers: callers[part.entry.id] ?? [], hasFormerNameInText: part.hasFormerName
                )
            },
            listGaps: listGaps, readAt: readAt, viewSources: views.sources, viewsReadFromText: views.readFromText
        )
    }
}

/// Reads masked texts by the names of one database.
struct RoutineScan {
    let driver: DriverID
    private let scanner: RoutineScanner

    /// - Parameter database: the one of the connection.
    init(driver: DriverID, objects: [SchemaObject], routines: [RoutineID], database: String?) {
        self.driver = driver
        scanner = RoutineScanner(
            driver: driver, names: TableNames(objects, kinds: [.table, .view], driver: driver, database: database),
            routines: RoutineNames(routines), home: nil
        )
    }

    /// Nil without a text.
    func uses(of id: RoutineID, facts: RoutineFacts, text: RoutineText) -> (uses: RoutineUses, hasFormerName: Bool)? {
        guard let masked = text.text else { return nil }
        return (
            scanner.scan(masked, of: id, facts: facts, form: text.form), RoutineMerge.hasFormerName(masked, of: id, driver: driver)
        )
    }

    /// What a view reads and calls. A view has no kind here, and is read like
    /// a function without parameters.
    fileprivate func uses(ofView view: TableRef, text: String) -> RoutineUses {
        let id = RoutineID(kind: .function, name: view.name, database: view.database)
        return scanner.scan(text, of: id, facts: RoutineFacts(settings: [], events: []), form: .statement)
    }

    /// Changes when the same text can give another result: with the scanner,
    /// and with the tables and routines that a name can mean. Higher for a
    /// later scanner, as `BerryStore.applyRoutineUses` wants it.
    static func version(objects: [SchemaObject], routines: [RoutineID], database: String?) -> Int {
        func line(_ kind: String, _ database: String?, _ name: String) -> String {
            [kind, (database ?? "").spelledOut, name.spelledOut].joined(separator: TableRef.separator)
        }
        var names = [database ?? ""]
        names += Set(objects.map { line($0.kind.rawValue, $0.database, $0.name) }).sorted()
        names.append("")
        names += Set(routines.map { line($0.kind.rawValue, $0.database, $0.name) }).sorted()
        let hash = UInt64(ContentHash.fnv1a64(names.joined(separator: "\n")), radix: 16) ?? 0
        return RoutineScanner.version << 40 | Int(hash & 0xff_ffff_ffff)
    }
}

/// What the views of a database read and call.
struct RoutineViews {
    var calls: [(view: TableRef, routines: [RoutineID])] = []
    var sources: [ViewSources] = []
    var readFromText: Set<TableRef> = []

    init() {}

    /// - Parameters:
    ///   - known: the sources that the server told.
    ///   - texts: the queries of the views, masked.
    init(known: [ViewSources], texts: [(view: TableRef, text: String)], scan: RoutineScan) {
        sources = known
        let told = Set(known.map { ObjectKey($0.view) })
        for (view, text) in texts {
            let uses = scan.uses(ofView: view, text: text)
            let called = RoutineMerge.called(by: uses)
            if !called.isEmpty { calls.append((view, called)) }
            // SQLite has no list of what a view reads. The others leave a view
            // out when the account may not see it, which stays not known.
            guard scan.driver == .sqlite || scan.driver == .libsql, !told.contains(ObjectKey(view)) else { continue }
            var seen: Set<ObjectKey> = [ObjectKey(view)]
            let read = uses.uses.compactMap { use -> TableRef? in
                guard use.action == .reads, case .object(let table) = use.target, seen.insert(ObjectKey(table)).inserted else { return nil }
                return table
            }
            guard !read.isEmpty else { continue }
            sources.append(ViewSources(view: view, sources: read))
            readFromText.insert(view)
        }
    }
}
