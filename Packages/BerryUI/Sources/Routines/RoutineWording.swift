import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// The words on the page of a function, procedure or trigger, and in the list
/// of those that use a table. Those that the screen of all routines has too are
/// in `RoutinesText`, and why something was not read is in `RoutineWords`.
///
/// None says that nothing uses a table: a routine that was not read in full can
/// use any. So what was found stands with the number of those that were read.
enum RoutineWording {
    // MARK: How a use is known

    static func basis(_ basis: RoutineUse.Basis) -> String {
        switch basis {
        case .server: L("The server names it")
        case .text: L("Found in the text")
        }
    }

    // MARK: What a routine uses

    static func title(_ part: RoutinePart) -> String {
        switch part {
        case .writes: L("Writes To")
        case .reads: L("Reads From")
        case .uses: L("Uses, Without Saying How")
        case .calls: L("Calls")
        case .named: L("Named in the Text")
        case .properties: L("Properties")
        case .calledBy: L("Called By")
        }
    }

    /// Two tables can have triggers of one name, and one of them was clicked.
    static func opened(besides others: Int) -> String {
        L("The trigger that was opened. Others with the same name below: \(others)")
    }

    /// As it is written in the text where it is no known object.
    static func name(of target: RoutineUse.Target, besides object: SchemaObject) -> String {
        switch target {
        case .object(let table): ObjectText.name(of: table, besides: object)
        case .routine(let id): name(of: id, besides: object)
        case .elsewhere(let name), .notFound(let name), .temporary(let name): name
        case .oneOf(let tables): tables.map { ObjectText.name(of: $0, besides: object) }.joined(separator: ", ")
        }
    }

    static func name(of id: RoutineID, besides object: SchemaObject) -> String {
        ObjectText.name(of: TableRef(database: id.database, name: id.name), besides: object)
    }

    /// What else is known about a use. A name that leads to no known object is
    /// not called a missing table: a trigger can name its rows so.
    ///
    /// Whether a called routine was read in full comes from the store, since
    /// the server was asked about the one that calls it alone.
    static func note(on row: RoutineUseRow, _ recorded: RecordedRoutine? = nil) -> String {
        var parts: [String] = []
        switch row.target {
        case .object: break
        case .routine(let id): if recorded?.unread.contains(id) == true { parts.append(L("Not read in full")) }
        case .elsewhere: parts.append(L("In another database or on another server"))
        case .notFound: parts.append(L("Not known to BerryDB. The text itself can define this name."))
        case .temporary: parts.append(L("Temporary"))
        case .oneOf: parts.append(L("Who runs it decides which one is meant"))
        }
        if let synonym = row.synonym { parts.append(L("By the synonym \(synonym)")) }
        if !row.columns.isEmpty { parts.append(ObjectText.columns(row.columns)) }
        return parts.joined(separator: " · ")
    }

    static let nothingFound = L("No table, view, function or procedure was found in what was read.")

    static func noCallers(among searched: Int) -> String {
        L("Found no function, procedure, trigger or view that calls it, among the \(searched) functions, procedures and triggers that were read.")
    }

    // MARK: What stands above

    /// Why it is not read in full, each reason once.
    static func missing(_ routine: RoutineInfo) -> [String] { RoutinesText.eachReason(routine.uses.gaps) }

    /// A change that the server dates later than the kept text, which is the
    /// same all the same. Not for the main actor: a text can have a million
    /// characters.
    static func unexplainedChange(_ routine: RoutineInfo, _ recorded: RecordedRoutine?) -> [String] {
        guard let changedAt = routine.entry.changedAt, let version = recorded?.versions[routine.id], changedAt > version.since,
              let kept = version.text, kept == routine.text?.text else { return [] }
        let isMasked = kept.contains(SQLSecretRedactor.mask)
        return [L("The server says that it was changed on \(RoutinesText.date(changedAt)). The kept text is the same.")]
            + (isMasked ? [L("A masked value can be what changed.")] : [])
    }

    // MARK: What was searched

    /// Below what uses a table and what calls a routine. SQLite allows no
    /// subquery in a default or a check
    /// (https://www.sqlite.org/lang_createtable.html).
    static func notSearched(_ driver: DriverID) -> String {
        let rest = L("Column defaults, checks, scheduled jobs and other applications were not searched.")
        return switch driver {
        case .postgres: L("Column defaults, checks, rules, event triggers, scheduled jobs and other applications were not searched.")
        case .sqlite, .libsql: L("Other applications were not searched.")
        case .sqlserver: rest + " " + L("Other databases were not searched.")
        default: rest
        }
    }

    // MARK: Properties

    struct Property: Identifiable, Equatable {
        let label: String
        let value: String

        var id: String { label }
    }

    /// What the server tells. What it does not tell is left out.
    static func properties(of routine: RoutineInfo, on driver: DriverID) -> [Property] {
        let entry = routine.entry, facts = entry.facts
        var list = [Property(label: L("Kind"), value: kind(entry.id))]
        func add(_ label: String, _ value: String?) {
            if let value, !value.isEmpty { list.append(Property(label: label, value: value)) }
        }
        add(L("Language"), facts.language)
        add(L("Parameters"), facts.signature)
        add(runsAs, facts.runsAs.map(account))
        if entry.id.kind == .trigger { add(runsOn, times(facts, onTruncateToo: driver == .postgres && runsOnTruncate(routine))) }
        add(L("Own settings"), facts.settings.joined(separator: "\n"))
        add(L("Last changed"), entry.changedAt.map(RoutinesText.date))
        add(L("State"), facts.isDisabled.map { $0 ? L("Turned off") : L("Turned on") })
        return list
    }

    /// The history names the same facts.
    static var runsAs: String { L("Runs as") }
    static var runsOn: String { L("Runs on") }

    /// TRUNCATE is no `TableTrigger.Event`, and `pg_get_triggerdef` writes it
    /// as the last event, before the table
    /// (https://www.postgresql.org/docs/current/sql-createtrigger.html).
    private static func runsOnTruncate(_ routine: RoutineInfo) -> Bool {
        guard let text = routine.text?.text, let found = text.range(of: " TRUNCATE ON ") else { return false }
        // The condition and the arguments stand behind it and can say anything.
        return text.range(of: " FOR EACH ").map { found.lowerBound < $0.lowerBound } ?? false
    }

    static func kind(_ id: RoutineID) -> String {
        RoutinesText.kind(id.kind, on: id.table.map { RoutinesText.name(of: $0) })
    }

    /// The name is there only when the server was just asked. The store keeps
    /// none, and an empty one says no more than that it is another account.
    static func account(_ runsAs: RoutineFacts.RunsAs) -> String {
        switch runsAs {
        case .caller: L("whoever runs it")
        case .owner(let name?) where !name.isEmpty: L("its owner, \(name)")
        case .owner: L("its owner")
        case .account(let name): RoutinesText.account(name)
        }
    }

    /// Nil when the server says neither. TRUNCATE and statements that change
    /// the schema are no `TableTrigger.Event`.
    static func times(_ facts: RoutineFacts, onTruncateToo: Bool = false) -> String? {
        let known = facts.events.map(\.rawValue) + (onTruncateToo ? ["TRUNCATE"] : [])
        let events = known.isEmpty ? L("other statements") : known.joined(separator: ", ")
        return facts.timing.map { $0 + " " + events } ?? (known.isEmpty ? nil : events)
    }

    // MARK: What uses a table

    /// What stands beside a routine. A trigger of the table says so before what
    /// it does with it.
    static func ways(of row: TableRoutineRow) -> String {
        let ways = row.isOfTable && row.way != .trigger ? [.trigger, row.way] : [row.way]
        return ways.map { way($0) }.joined(separator: " · ")
    }

    static func way(_ way: TableRoutineRow.Way) -> String {
        switch way {
        case .writes: L("Writes to it")
        case .writesAndReads: L("Writes to it and reads it")
        case .reads: L("Reads it")
        case .uses: L("Uses it")
        case .named: L("Named in the text")
        case .trigger: L("Runs when its rows change")
        case .through(let view): RoutinesText.through(RoutinesText.name(of: view))
        }
    }

    static func alsoWrites(_ tables: [TableRef], besides object: SchemaObject) -> String {
        L("Also writes to: \(tables.map { ObjectText.name(of: $0, besides: object) }.joined(separator: ", "))")
    }

    /// The first sentences below the list, and the only ones where the list is
    /// empty. What was made or changed since the last reading is not in it.
    static func found(_ routines: TableRoutines, on driver: DriverID) -> String {
        searched(routines, on: driver) + " " + L("Last read on \(RoutinesText.date(routines.readAt)).")
    }

    private static func searched(_ routines: TableRoutines, on driver: DriverID) -> String {
        let searched = routines.searched
        if routines.isOfEmptyList { return RoutinesText.noneListed(driver) + "." }
        if routines.rows.isEmpty { return RoutinesText.noneNames(among: searched) }
        // The server can name a routine whose text could not be read.
        if searched < routines.count {
            return L("The server also names those whose text was not searched. Texts searched: \(searched)")
        }
        return searched == 1
            ? L("Found in the only function, procedure or trigger that was read.")
            : L("Found among \(searched) functions, procedures and triggers.")
    }

    /// Why others can use it all the same.
    static func canBeMissing(_ routines: TableRoutines, on driver: DriverID) -> [String] {
        let hidden = routines.canBeMissing
        return (hidden > 0 ? [RoutinesText.canBeMissing(hidden)] : []) + listGaps(routines.listGaps, on: driver)
    }

    /// The same for a call.
    static func callersCanBeMissing(_ recorded: RecordedRoutine, of id: RoutineID, on driver: DriverID) -> [String] {
        let hidden = recorded.canBeMissing[id] ?? 0
        return (hidden > 0 ? [L("Not read in full, so they can call it too: \(hidden)")] : []) + listGaps(recorded.listGaps, on: driver)
    }

    /// SQL Server says of no single object that the account may not see it. A
    /// right that is known to be missing says that already.
    static func listGaps(_ gaps: [RoutineGap], on driver: DriverID) -> [String] {
        var seen = Set<String>()
        let missing = gaps.map { RoutineWords.listReason($0) }.filter { seen.insert($0).inserted }
        let lacksRight = gaps.contains { if case .missingRight = $0 { true } else { false } }
        return driver == .sqlserver && !lacksRight ? missing + [L("SQL Server lists only what the account may see.")] : missing
    }

    // MARK: Nothing stored

    static let notReadYet = L("Functions, procedures and triggers were not read yet") + "."
    static let notReadHere = L("Functions, procedures and triggers were not read for this connection.")
    static let schemaNotRead = L("This schema is not read. “Schemas to Index…” sets which are") + "."
}

/// The parts of the page of a function, procedure or trigger, in their order.
/// The callers come from the store and can be there later than the rest, so
/// nothing stands below them.
enum RoutinePart: CaseIterable {
    case writes, reads, uses, calls, named, properties, calledBy

    /// Nothing can call a trigger.
    static func parts(of id: RoutineID) -> [Self] { id.kind == .trigger ? allCases.filter { $0 != .calledBy } : allCases }

    /// Nil for what is no use by the routine itself.
    var action: RoutineUse.Action? {
        switch self {
        case .writes: .writes
        case .reads: .reads
        case .uses: .uses
        case .calls: .calls
        case .named: .named
        case .properties, .calledBy: nil
        }
    }
}

/// One thing that a routine uses, with all columns that are known of it.
struct RoutineUseRow: Equatable {
    let target: RoutineUse.Target
    let basis: RoutineUse.Basis
    let synonym: String?
    var columns: [String]

    /// In the order of `uses`. What the server says and what the text says of
    /// one target stay apart.
    static func rows(of uses: [RoutineUse], doing action: RoutineUse.Action) -> [Self] {
        var rows: [Self] = []
        var places: [RoutineUse: Int] = [:]
        for use in uses where use.action == action {
            let key = RoutineUse(target: use.target, action: action, basis: use.basis, synonym: use.synonym)
            let place = places[key] ?? rows.count
            if place == rows.count {
                places[key] = place
                rows.append(Self(target: use.target, basis: use.basis, synonym: use.synonym, columns: []))
            }
            if let column = use.column, !rows[place].columns.contains(column) { rows[place].columns.append(column) }
        }
        return rows
    }
}

/// How one routine uses a table or view. A routine has two when only the text
/// says that it writes, and the server that it reads.
struct TableRoutineRow: Equatable, Sendable {
    enum Way: Equatable, Sendable {
        case writes, writesAndReads, reads, uses, named
        /// It belongs to the table and names it nowhere.
        case trigger
        case through(TableRef)
    }

    let routine: RoutineID
    let way: Way
    let basis: RoutineUse.Basis
    let isDisabled: Bool
    /// One that was not can use more than the row says.
    let isReadInFull: Bool
    /// A change of the rows runs it, whatever else it does with the table.
    let isOfTable: Bool
    /// The other tables that a trigger writes to, in the first row of it.
    var alsoWrites: [TableRef] = []

    /// The triggers of the table come first: they run at each change, and a
    /// long list is cut. Then those that write.
    static func rows(of use: RoutineCatalog.TableUse, on table: TableRef) -> [Self] {
        var own: [Self] = [], others: [Self] = [], told = Set<RoutineID>()
        func add(_ routine: RoutineInfo, _ way: Way, _ basis: RoutineUse.Basis) {
            let alsoWrites = told.insert(routine.id).inserted ? use.alsoWrites[routine.id] ?? [] : []
            let row = Self(
                routine: routine.id, way: way, basis: basis, isDisabled: routine.entry.facts.isDisabled == true,
                isReadInFull: routine.isReadInFull, isOfTable: routine.id.isTrigger(of: table), alsoWrites: alsoWrites
            )
            if row.isOfTable { own.append(row) } else { others.append(row) }
        }
        let readers = Set(use.reads.map(\.id))
        var inOneRow = Set<RoutineID>()
        for routine in use.writes {
            let writes = basis(routine, table, [.writes])
            if readers.contains(routine.id), basis(routine, table, [.reads]) == writes {
                inOneRow.insert(routine.id)
                add(routine, .writesAndReads, writes)
            } else {
                add(routine, .writes, writes)
            }
        }
        for routine in use.reads where !inOneRow.contains(routine.id) { add(routine, .reads, basis(routine, table, [.reads])) }
        for routine in use.uses { add(routine, .uses, basis(routine, table, [.uses, .calls])) }
        for routine in use.triggers { add(routine, .trigger, .server) }
        for (view, routine) in use.throughViewsAlone {
            add(routine, .through(view), basis(routine, view, [.reads, .writes, .uses, .calls, .named]))
        }
        for routine in use.named { add(routine, .named, .text) }
        return own + others
    }

    private static func basis(_ routine: RoutineInfo, _ table: TableRef, _ actions: Set<RoutineUse.Action>) -> RoutineUse.Basis {
        let isTold = routine.uses.uses.contains { use in
            guard use.basis == .server, actions.contains(use.action), case .object(let used) = use.target else { return false }
            return used.database == table.database && used.name == table.name
        }
        return isTold ? .server : .text
    }
}

/// What the page of a table or view shows of `RoutineCatalog.TableUse`. Not for
/// the main actor: thousands of routines can use one table.
struct TableRoutines: Equatable, Sendable {
    /// The screen of all routines shows the rest.
    static let mostRows = 20

    /// The first ones.
    let rows: [TableRoutineRow]
    let isCut: Bool
    /// How many routines were found, of which one can have two rows.
    let count: Int
    /// How many were searched, and how many can use it unseen.
    let searched: Int
    let canBeMissing: Int
    let listGaps: [RoutineGap]
    let readAt: Date

    /// The database has none at all, as far as the server tells. One whose text
    /// was not read is in `canBeMissing`.
    var isOfEmptyList: Bool { count == 0 && searched == 0 && canBeMissing == 0 && listGaps.isEmpty }

    init(_ use: RoutineCatalog.TableUse, on table: TableRef) {
        let all = TableRoutineRow.rows(of: use, on: table)
        rows = Array(all.prefix(Self.mostRows))
        isCut = all.count > Self.mostRows
        count = Set(all.map(\.routine)).count
        searched = use.searched
        canBeMissing = use.canBeMissing.count
        listGaps = use.listGaps
        readAt = use.readAt
    }
}
