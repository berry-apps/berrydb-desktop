import BerryDriverKit
import Foundation

/// The functions, procedures and triggers that a schema change can break, by
/// what is stored of them. Each is in one list at most, but for those in
/// `namedAbove`: one can use another changed name too, and one that was not
/// read in full keeps its mark.
///
/// It never says that no other uses the changed names: one that was not read
/// in full can use any.
public struct RoutineReach: Sendable, Equatable {
    public struct Match: Sendable, Equatable {
        /// How the use is known, the surest first.
        public enum Basis: Sendable, Comparable {
            /// The server names it.
            case server
            /// The name stands in the text, where it can also be that of
            /// something else.
            case text
            /// A view that it uses leads to the changed name.
            case view
        }

        public let id: RoutineID
        public let basis: Basis
        public let isReadInFull: Bool
        /// Of a trigger that is turned off.
        public let isDisabled: Bool

        public init(id: RoutineID, basis: Basis, isReadInFull: Bool, isDisabled: Bool = false) {
            self.id = id
            self.basis = basis
            self.isReadInFull = isReadInFull
            self.isDisabled = isDisabled
        }
    }

    /// One that uses a changed table, itself or through a view, or that is a
    /// trigger of it.
    public struct User: Sendable {
        /// A view that reads a changed table, itself or through other views.
        public struct View: Sendable, Equatable {
            public let view: TableRef
            public let table: TableRef

            public init(view: TableRef, table: TableRef) {
                self.view = view
                self.table = table
            }
        }

        public let id: RoutineID
        public let uses: RoutineUses
        /// Masked. Those of `sources(on:)`.
        public var texts: [String]
        public var views: [View]
        public let isDisabled: Bool
        /// Whether it can use nothing unseen. A gap in `uses` can leave that
        /// so, as columns that the server has not told yet.
        public let isReadInFull: Bool

        /// - Parameter isReadInFull: Nil where any gap in `uses` can hide a use.
        public init(
            id: RoutineID, uses: RoutineUses, texts: [String] = [], views: [View] = [], isDisabled: Bool = false, isReadInFull: Bool? = nil
        ) {
            self.id = id
            self.uses = uses
            self.isReadInFull = isReadInFull ?? uses.isReadInFull
            self.texts = texts
            self.views = views
            self.isDisabled = isDisabled
        }
    }

    /// Those that use a changed name.
    public var matches: [Match] = []
    /// The triggers of a removed table, which go with it: PostgreSQL
    /// (https://www.postgresql.org/docs/current/sql-droptable.html), MySQL
    /// (https://dev.mysql.com/doc/refman/8.4/en/drop-table.html), MariaDB
    /// (https://mariadb.com/kb/en/drop-table/), SQL Server
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/drop-table-transact-sql)
    /// and SQLite (https://www.sqlite.org/lang_droptable.html).
    public var removed: [Match] = []
    /// Those that the driver named as users of a removed column. The review
    /// has them among its warnings, with what becomes of them.
    public var namedAbove: [RoutineID] = []
    /// Whether the server itself names all of these, and none was found in a
    /// text.
    public var isNamedAboveCertain = true
    /// How many use a changed table and are not known to use a changed column:
    /// they can do so by `SELECT *`, or their text is not kept. Where SQL Server
    /// names the columns that one uses, it is not among them.
    public var withoutColumn = 0
    /// How many of these are in `namedAbove`, for another changed name.
    private var withoutColumnAbove = 0
    /// Those that can use a changed name unseen, without those in `matches`
    /// and `removed`, which have the mark themselves.
    public var notReadInFull: [RoutineID] = []
    /// How many were read. Every sentence about what was found names it.
    public var searched = 0
    /// Why some can be missing from the list of the server.
    public var listGaps: [RoutineGap] = []
    /// When they were read. What was made or changed since is not known.
    public var readAt: Date?
    /// The changed tables for which they are not known.
    public var uncheckedTables: [TableRef] = []

    /// How many are known to be reached.
    public var found: Int { reached.count }
    /// How many others can be.
    public var notKnown: Int { withoutColumn - withoutColumnAbove + Set(notReadInFull).subtracting(reached).count }
    private var reached: Set<RoutineID> { Set((matches + removed).map(\.id) + namedAbove) }

    public init() {}

    /// Not for the main thread.
    /// - Parameters:
    ///   - canBeMissing: those that can use one of the tables unseen.
    ///   - views: the views whose query names what is changed.
    public init(
        of statements: [PlannedStatement], users: [User], canBeMissing: [RoutineID], searched: Int, listGaps: [RoutineGap],
        views: [TableRef], driver: DriverID
    ) {
        self.searched = searched
        self.listGaps = listGaps
        let changed = ChangedName.all(in: statements), named = Self.named(in: statements)
        namedAbove = named.ids
        isNamedAboveCertain = named.isCertain
        let gone = statements.flatMap(\.changes).compactMap { change -> TableRef? in
            if case .dropTable(let table, _) = change { table } else { nil }
        }
        var order: [RoutineID] = [], seen: Set<RoutineID> = [], found: [RoutineID: Match.Basis] = [:]
        var unread: Set<RoutineID> = [], disabled: Set<RoutineID> = [], open: Set<RoutineID> = [], leaving: Set<RoutineID> = []
        for user in users where !Task.isCancelled {
            if seen.insert(user.id).inserted { order.append(user.id) }
            if !user.isReadInFull { unread.insert(user.id) }
            if user.isDisabled { disabled.insert(user.id) }
            if gone.contains(where: { user.isTrigger(of: $0) }) { leaving.insert(user.id) }
            let told = named.names[user.id] ?? [], names = changed.filter { !told.contains($0) }
            if let basis = user.basis(for: names, views: views, driver: driver) {
                found[user.id] = min(found[user.id] ?? basis, basis)
            }
            if user.isOpen(for: names, on: driver) { open.insert(user.id) }
        }
        for id in order {
            func match(_ basis: Match.Basis) -> Match {
                Match(id: id, basis: basis, isReadInFull: !unread.contains(id), isDisabled: disabled.contains(id))
            }
            if leaving.contains(id) {
                removed.append(match(.server))
            } else if let basis = found[id] {
                matches.append(match(basis))
            } else if unread.contains(id) {
                notReadInFull.append(id)
            } else if open.contains(id) {
                withoutColumn += 1
                if named.names[id] != nil { withoutColumnAbove += 1 }
            }
        }
        notReadInFull += canBeMissing.filter { seen.insert($0).inserted }
    }

    /// For which names the warnings have a routine. Of those in partitions
    /// they name only the first.
    private static func named(
        in statements: [PlannedStatement]
    ) -> (ids: [RoutineID], names: [RoutineID: Set<ChangedName>], isCertain: Bool) {
        let before = NamesBefore(statements.flatMap(\.changes))
        var ids: [RoutineID] = [], names: [RoutineID: Set<ChangedName>] = [:], isCertain = true
        for statement in statements {
            for case .columnUsed(let uses) in statement.risks {
                let table = statement.changes.first { $0.table == uses.table }.flatMap(before.table(of:)) ?? uses.table
                for dependent in uses.dependents ?? [] where dependent.table == nil {
                    guard let id = dependent.routine else { continue }
                    if !dependent.isCertain { isCertain = false }
                    if names[id] == nil { ids.append(id) }
                    names[id, default: []].insert(ChangedName(table: table, column: uses.column))
                }
            }
        }
        return (ids, names, isCertain)
    }
}

extension RoutineReach.User {
    /// Whose texts belong in `texts`: its own, and for a trigger of PostgreSQL
    /// those of the functions it calls. They read the changed row without
    /// naming its table. Elsewhere the text of the trigger does that itself.
    public func sources(on driver: DriverID) -> [RoutineID] {
        guard id.kind == .trigger, driver == .postgres else { return [id] }
        return [id] + uses.uses.compactMap { use in
            guard use.action == .calls, case .routine(let called) = use.target else { return nil }
            return called
        }
    }

    /// Whether the texts can tell more about one of `changed` than the server.
    public func needsText(for changed: [ChangedName], on driver: DriverID) -> Bool {
        changed.contains { name in name.column != nil && isUser(of: name.table) && !isTold(name, on: driver) }
    }

    /// Whether it can use a column in `changed` without a word of it.
    fileprivate func isOpen(for changed: [ChangedName], on driver: DriverID) -> Bool {
        needsText(for: changed, on: driver) || changed.contains { name in
            name.column != nil && views.contains { Self.isSame($0.table, name.table) }
        }
    }

    fileprivate func basis(for changed: [ChangedName], views: [TableRef], driver: DriverID) -> RoutineReach.Match.Basis? {
        var words: Set<String>?
        func isInText(_ column: String) -> Bool {
            let read: Set<String> = words ?? texts.reduce(into: []) { $0.formUnion(Self.words(in: $1, driver: driver)) }
            words = read
            return read.contains(column.lowercased())
        }
        /// Two columns of PostgreSQL can differ in their case alone. SQL Server
        /// can give a name as the text has it: in example D of
        /// https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-sql-referenced-entities-transact-sql
        /// the column `c1` is `C1`. By the collation of the database that can be
        /// another column, so it counts as a name in the text.
        func isInUse(_ column: String, _ use: RoutineUse) -> Bool {
            (use.basis == .text || driver != .postgres) && use.column?.lowercased() == column.lowercased()
        }
        func surest(_ name: ChangedName) -> RoutineReach.Match.Basis? {
            let named = mentions(of: name.table), through = self.views.filter { Self.isSame($0.table, name.table) }
            guard let column = name.column else {
                if isTrigger(of: name.table) || named.contains(where: { $0.basis == .server && $0.target.isOne }) { return .server }
                return !named.isEmpty ? .text : !through.isEmpty ? .view : nil
            }
            if named.contains(where: { $0.basis == .server && ($0.column == column || $0.allColumns == .used) }) { return .server }
            if named.contains(where: { isInUse(column, $0) }) { return .text }
            if isUser(of: name.table), !isTold(name, on: driver), isInText(column) { return .text }
            return through.contains { entry in views.contains { Self.isSame($0, entry.view) } } ? .view : nil
        }
        var found: RoutineReach.Match.Basis?
        for name in changed {
            guard let basis = surest(name) else { continue }
            if basis == .server { return .server }
            found = min(found ?? basis, basis)
        }
        return found
    }

    fileprivate func isTrigger(of table: TableRef) -> Bool { id.table.map { Self.isSame($0, table) } ?? false }

    private func isUser(of table: TableRef) -> Bool { isTrigger(of: table) || !mentions(of: table).isEmpty }

    private func mentions(of table: TableRef) -> [RoutineUse] {
        uses.uses.filter { use in
            switch use.target {
            case .object(let used): Self.isSame(used, table)
            case .oneOf(let several): several.contains { Self.isSame($0, table) }
            default: false
            }
        }
    }

    /// Whether the server says which columns of the table it uses. For a
    /// trigger it does not say which of the changed row. PostgreSQL names no
    /// column for a use of the whole row, as in `to_jsonb(o)`, and leaves out the
    /// table where it names another column of it (`find_expr_references_walker`
    /// in https://github.com/postgres/postgres/blob/REL_18_STABLE/src/backend/catalog/dependency.c).
    private func isTold(_ name: ChangedName, on driver: DriverID) -> Bool {
        let named = mentions(of: name.table).filter { $0.basis == .server }, columns = named.compactMap(\.column)
        if let column = name.column, columns.contains(column) || named.contains(where: { $0.allColumns == .used }) { return true }
        return driver != .postgres && !columns.isEmpty && !isTrigger(of: name.table) && !uses.gaps.contains(.columnsNotResolved)
            && !named.contains { $0.allColumns == .notKnown }
    }

    /// A reference of the store has no `catalog`.
    private static func isSame(_ one: TableRef, _ other: TableRef) -> Bool { one.database == other.database && one.name == other.name }

    /// The names in a text, in lower case, without its comments. A body can be
    /// a string (https://www.postgresql.org/docs/current/sql-createfunction.html),
    /// and a statement that it runs a string in that one.
    private static func words(in text: String, driver: DriverID, depth: Int = 0) -> Set<String> {
        let tokens = RoutineTokens(text, driver: driver, settings: RoutineTokens.Settings([], driver: driver))
        var words: Set<String> = []
        for (place, item) in tokens.items.enumerated() {
            switch item.kind {
            case .word, .quotedName: words.insert(tokens.value(place).lowercased())
            case .string where depth < 3: words.formUnion(Self.words(in: tokens.value(place), driver: driver, depth: depth + 1))
            default: break
            }
        }
        return words
    }
}

extension RoutineUse.Target {
    fileprivate var isOne: Bool { if case .object = self { true } else { false } }
}
