import BerryCore
import BerryDiagram
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import Observation

/// What was read for the diagram of a table with those next to it, or of a
/// schema.
struct DiagramReading: Sendable, Equatable {
    enum Interruption: Sendable, Equatable {
        case stopped
        /// The reason, for a person to read.
        case failed(String)
    }

    /// The table the diagram was opened from. Nil for a schema.
    let root: DiagramNodeID?
    var choice = DiagramChoice()
    /// The table, its neighbours and what was added, without what was taken
    /// off. A table that was not read has a card that says so, so that no part
    /// of an unfinished diagram looks finished.
    var model: DiagramModel
    /// The tables next to the root that are left out, beyond the limit.
    var omittedTables: [TableRef] = []
    /// The tables of a schema by name, when they are too many to be shown.
    /// A person chooses the one to start with.
    var tablesToChoose: [TableRef] = []
    /// The same tables by the card of their group. Then `model` has groups in
    /// place of tables. Empty when they fall into no groups.
    var groups: [DiagramNodeID: DiagramGrouping.Group] = [:]
    /// Whether the groups have any key, in one of them or between two.
    var groupsHaveKeys = false
    /// How many more tables refer to the one whose children were asked for.
    var furtherChildCount = 0
    /// The keys on the diagram whose parent the server does not name.
    var unnamedParentCount = 0
    /// The table the root is a partition of, when the keys that lead to the
    /// root were declared for that one.
    var partitionedRoot: String?
    var readAt = Date()
    /// Why the reading ended early. Nil when it is complete.
    var interruption: Interruption?

    /// What the check for likely relationships went by. Nil without one.
    var likely: DiagramLikelyCheck?
    /// What people decided about relationships. Nil where nothing can be
    /// decided.
    var decided: DecidedRelationships?
    /// Whether the decisions could not be read, so that lines can be missing
    /// or be shown that somebody ruled out.
    var lacksDecisions = false

    /// What does not count now, about the tables that are here.
    var unsettled: [RelationshipDecisions.Unsettled] {
        guard let unsettled = decided?.unsettled, !unsettled.isEmpty else { return [] }
        let here = Set(model.tables.map(\.id))
        return unsettled.filter { unsettled in
            let owner = unsettled.entry.place.owner
            return here.contains(DiagramNodeID(TableRef(database: owner.database, name: owner.name)))
        }
    }

    var omittedTableCount: Int { omittedTables.count }

    /// These tables alone, as a diagram of their own.
    func only(_ tables: Set<DiagramNodeID>) -> DiagramReading {
        var part = model
        for table in model.tables where !tables.contains(table.id) { part.remove(table.id) }
        return DiagramReading(root: root.flatMap { tables.contains($0) ? $0 : nil }, model: part, readAt: readAt)
    }

    /// Takes a table off the diagram, also for the next reading.
    mutating func remove(_ table: DiagramNodeID) {
        model.remove(table)
        choice.removed.insert(table)
        unnamedParentCount = model.unnamedParentCount
    }
}

/// What a person changed about the tables on a diagram. It holds for every
/// later reading of the diagram too.
struct DiagramChoice: Sendable, Equatable {
    /// Also those that were taken off later, to be put back with the others.
    fileprivate(set) var added: [TableRef] = []
    fileprivate(set) var removed: Set<DiagramNodeID> = []
    var likely = DiagramLikelyChoice()

    mutating func add(_ tables: [TableRef]) {
        added += tables
        removed.subtract(tables.map { DiagramNodeID($0) })
    }

    mutating func putBack() { removed = [] }

    /// Tables that have another name now, or were only planned before.
    mutating func follow(_ tables: [DiagramNodeID: TableRef]) {
        added = added.map { tables[DiagramNodeID($0)] ?? $0 }
        removed = Set(removed.map { id in tables[id].map { DiagramNodeID($0) } ?? id })
        add(tables.filter { DiagramPlan.isNew($0.key) }.map(\.value))
    }

    /// Adds as many of `children` as are added at once.
    /// - Returns: how many more there are.
    fileprivate mutating func add(children: [TableRef], besides first: [TableRef]) -> Int {
        let new = DiagramModelBuilder.tables(children, besides: tables(after: first))
        add(Array(new.prefix(DiagramModelBuilder.neighbourLimit)))
        return max(new.count - DiagramModelBuilder.neighbourLimit, 0)
    }

    /// `first` and the added tables, each once, without the removed ones.
    func tables(after first: [TableRef]) -> [TableRef] {
        (first + DiagramModelBuilder.tables(added, besides: first)).filter { !removed.contains(DiagramNodeID($0)) }
    }
}

extension DiagramModel {
    fileprivate var unnamedParentCount: Int { relationships.count { !$0.constraint.isTargetKnown } }
}

/// Reads the diagram of a table or a schema. The state changes on the main
/// actor; the reads and everything whose time grows with the number of keys do
/// not run there.
@MainActor
@Observable
final class DiagramLoader {
    enum Progress: Sendable, Equatable {
        case keys
        case columns(tableCount: Int)
        /// How many tables of a schema have their columns.
        case portion(Int, of: Int)
    }

    /// The most tables of a schema that a diagram opens with.
    nonisolated static let schemaLimit = 200
    /// The most that an open one can grow to when it is read again.
    nonisolated static let openSchemaLimit = 400
    /// How many tables are asked for at a time. The number that was read is
    /// shown, and a reading that is stopped keeps those.
    private nonisolated static let portion = 50
    /// How many groups can be taken in at a time.
    private nonisolated static let groupLimit = 60

    private(set) var subject: DiagramSubject
    /// Nil while nothing is being read.
    private(set) var progress: Progress?
    /// Nil until a reading ended.
    private(set) var reading: DiagramReading?

    /// Called once for each reading that ends, and not for a cancelled one.
    @ObservationIgnored var onEnd: @MainActor (DiagramReading) -> Void = { _ in }

    private let session: Session
    private let reader: DiagramReader
    /// The close of the connection that earlier diagrams used. A read that
    /// overtook it would lose the connection it had just opened.
    @ObservationIgnored private let release: Task<Void, Never>?
    @ObservationIgnored private var work: Task<Void, Never>?
    /// What is known so far, for a reading that is stopped or fails.
    @ObservationIgnored private var latest: DiagramReading

    /// The most the statements of a diagram may take to be read. On MySQL
    /// each table is asked for on its own.
    private nonisolated static let statementsLimit: Duration = .seconds(120)

    /// Reads the statements that make `tables`, on the connection that the
    /// diagram was read on.
    func statements(making tables: [TableRef]) -> @Sendable () async throws -> BackupService.Structure {
        let objects = tables.map { SchemaObject(kind: .table, name: $0.name, database: $0.database, catalog: subject.catalog) }
        return { [session, reader, release, database = subject.catalog] in
            await release?.value
            return try await reader.read(for: session, database: database, within: Self.statementsLimit) {
                try await BackupService.structure(of: objects, on: session.config.driver, from: $0)
            }
        }
    }

    var dialect: any SQLDialect { session.dialect }

    /// Every key that a path between tables can take. On MySQL and MariaDB
    /// the databases of `tables` are read, since a server has those of others
    /// too.
    func keys(around tables: [TableRef]) async throws -> [ForeignKeyConstraint] {
        let scope: SchemaScope = session.config.driver == .mysql
            ? .schemas(Set(tables.compactMap(\.database)).sorted()) : .allUserSchemas
        await release?.value
        return try await Catalog(session: session, reader: reader, database: subject.catalog).keys(.inScope(scope))
    }

    init(_ subject: DiagramSubject, session: Session, reader: DiagramReader, after release: Task<Void, Never>? = nil) {
        self.subject = subject
        self.session = session
        self.reader = reader
        self.release = release
        latest = Self.nothingRead(of: subject)
    }

    /// The table alone, waiting for its columns. Without a table for a schema.
    var placeholder: DiagramReading { Self.nothingRead(of: subject) }

    private static func nothingRead(of subject: DiagramSubject) -> DiagramReading {
        guard case .table(let table) = subject else { return DiagramReading(root: nil, model: DiagramModel(details: [], constraints: [])) }
        let root = DiagramModelBuilder.ref(of: table)
        return DiagramReading(
            root: DiagramNodeID(root),
            model: DiagramModelBuilder.model(of: [root], details: [], keys: [], unread: .loading)
        )
    }

    /// The next reading is of `subject`. One that is under way ends without a
    /// result.
    func change(to subject: DiagramSubject) {
        cancel()
        self.subject = subject
    }

    /// Reads from the beginning, unless a reading is under way.
    /// - Parameters:
    ///   - parent: a table whose children are added.
    ///   - limit: of a schema with more tables only the names are read.
    func start(_ choice: DiagramChoice = DiagramChoice(), addingChildrenOf parent: TableRef? = nil, limit: Int = schemaLimit) {
        guard progress == nil else { return }
        progress = .keys
        latest = Self.nothingRead(of: subject)
        let (subject, release) = (subject, release)
        let catalog = Catalog(session: session, reader: reader, database: subject.catalog)
        work = Task { [weak self] in
            await release?.value
            do {
                let report: @MainActor @Sendable (DiagramReading, Progress) -> Void = { reading, progress in
                    self?.note(reading, progress)
                }
                let reading = switch subject {
                case .table(let table):
                    try await Self.read(table, choice, addingChildrenOf: parent, from: catalog, report: report)
                case .schema(let schema, _, _):
                    try await Self.read(
                        nil, in: schema.map { .schemas([$0]) } ?? .allUserSchemas, limit: limit, choice, addingChildrenOf: parent,
                        from: catalog, report: report
                    )
                case .group(let tables, _, _, _):
                    try await Self.read(tables, in: nil, limit: limit, choice, addingChildrenOf: parent, from: catalog, report: report)
                case .saved(_, let tables, _, _):
                    // A person put each of them there and could read it then.
                    try await Self.read(
                        tables, in: nil, limit: .max, choice, addingChildrenOf: parent, from: catalog, absence: .missing, report: report
                    )
                }
                self?.end(reading)
            } catch {
                self?.fail(error)
            }
        }
    }

    /// Ends the reading now and keeps what it has. The server may go on with
    /// the statement for a while; nothing waits for it.
    func stop() {
        guard progress != nil else { return }
        work?.cancel()
        interrupt(.stopped)
    }

    /// Ends the reading without a result, for a diagram that is closed.
    func cancel() {
        work?.cancel()
        work = nil
        progress = nil
    }

    private func note(_ reading: DiagramReading, _ progress: Progress) {
        guard !Task.isCancelled else { return }
        latest = reading
        self.progress = progress
    }

    private func end(_ reading: DiagramReading) {
        guard !Task.isCancelled else { return }
        progress = nil
        self.reading = reading
        onEnd(reading)
    }

    private func fail(_ error: any Error) {
        guard !Task.isCancelled else { return }
        interrupt(.failed(DiagramText.reason(for: error)))
    }

    private func interrupt(_ interruption: DiagramReading.Interruption) {
        var reading = latest
        for index in reading.model.tables.indices where reading.model.tables[index].state == .loading {
            reading.model.tables[index].state = .failed(DiagramText.columnsNotRead())
        }
        reading.interruption = interruption
        reading.readAt = Date()
        progress = nil
        self.reading = reading
        onEnd(reading)
    }

    // MARK: Reading

    /// The database that is read, and how.
    private struct Catalog: Sendable {
        let session: Session
        let reader: DiagramReader
        let database: String?

        func keys(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
            try await reader.read(for: session, database: database) { try await $0.foreignKeyConstraints(reach) }
        }

        func details(of tables: [TableRef]) async throws -> [TableDetail] {
            let details = try await reader.read(for: session, database: database) { try await $0.tableDetails(tables) }
            return [.sqlite, .libsql].contains(session.config.driver) ? details.map { $0.markingRowID() } : details
        }

        /// Why a table that a key names has no columns. MySQL and MariaDB name
        /// the parent of a key also to an account that may not read it. On the
        /// other engines a named table that is not found is gone, or on SQLite
        /// was never made.
        var absence: DiagramTableState { session.config.driver == .mysql ? .noAccess : .missing }
    }

    /// The names say whether there are too many tables for one diagram. The
    /// keys come before the columns, as for one table.
    /// - Parameters:
    ///   - tables: nil for all that `scope` has.
    ///   - scope: nil when only `tables` are read, which are not grouped.
    private nonisolated static func read(
        _ tables: [TableRef]?, in scope: SchemaScope?, limit: Int, _ choice: DiagramChoice, addingChildrenOf parent: TableRef?,
        from catalog: Catalog, absence: DiagramTableState? = nil,
        report: @escaping @MainActor @Sendable (DiagramReading, Progress) -> Void
    ) async throws -> DiagramReading {
        var listed = tables ?? []
        if let scope {
            listed = DiagramModelBuilder.tables(
                try await catalog.reader.read(for: catalog.session, database: catalog.database) { try await $0.tableRefs(in: scope) }, besides: []
            )
        }
        var choice = choice
        var result = DiagramReading(root: nil, model: DiagramModel(details: [], constraints: []))
        guard listed.count <= limit else {
            result.tablesToChoose = listed
            result.choice = choice
            guard let scope else { return result }
            // Stopped from here on, there are the names to choose from.
            await report(result, .keys)
            let keys = try await catalog.keys(.inScope(scope))
            let grouping = try DiagramGrouping(tables: listed, keys: keys, largest: schemaLimit, count: groupLimit)
            // Where nearly all tables are left over, their names say more.
            let grouped = grouping.groups.reduce(0) { $0 + ($1.name == nil ? 0 : $1.tables.count) }
            guard grouped * 4 >= listed.count else { return result }
            result.groupsHaveKeys = !keys.isEmpty
            result.model = DiagramModel(grouping) { DiagramText.title(of: $0) }
            result.groups = Dictionary(uniqueKeysWithValues: zip(result.model.tables.map(\.id), grouping.groups))
            return result
        }
        if let parent {
            let children = DiagramModelBuilder.children(of: parent, in: try await catalog.keys(.touching([parent])))
            result.furtherChildCount = choice.add(children: children, besides: listed)
        }
        result.choice = choice
        let tables = choice.tables(after: listed)
        // A person can add tables of another schema.
        let others = DiagramModelBuilder.tables(tables, besides: listed)
        // Stopped from here on, the diagram has the names.
        result.model = DiagramModelBuilder.model(of: tables, details: [], keys: [], unread: .loading)
        await report(result, .keys)
        let keys = if let scope {
            try await catalog.keys(.inScope(scope)) + (others.isEmpty ? [] : catalog.keys(.from(others)))
        } else {
            try await catalog.keys(.from(tables))
        }
        var details: [TableDetail] = []
        func show(unread: DiagramTableState) {
            result.model = DiagramModelBuilder.model(of: tables, details: details, keys: keys, unread: unread)
            result.unnamedParentCount = result.model.unnamedParentCount
        }
        for start in stride(from: 0, to: tables.count, by: portion) {
            show(unread: .loading)
            await report(result, .portion(start, of: tables.count))
            details += try await catalog.details(of: Array(tables[start..<min(start + portion, tables.count)]))
        }
        show(unread: absence ?? catalog.absence)
        return result
    }

    /// Three reads. The keys around the table say which tables are shown.
    /// The keys those tables have come next, since the first read leaves out
    /// a key between two neighbours. The columns come last, so a diagram
    /// without all of its lines never has columns on its cards that make it
    /// look complete.
    private nonisolated static func read(
        _ table: SchemaObject, _ choice: DiagramChoice, addingChildrenOf parent: TableRef?, from catalog: Catalog,
        report: @escaping @MainActor @Sendable (DiagramReading, Progress) -> Void
    ) async throws -> DiagramReading {
        let root = DiagramModelBuilder.ref(of: table)
        let rootID = DiagramNodeID(root)
        let touching = try await catalog.keys(.touching([root] + DiagramModelBuilder.tables([parent].compactMap { $0 }, besides: [root])))
        let neighbours = DiagramModelBuilder.neighbours(of: root, in: touching)
        // The limit first: one taken off makes no room for another.
        let first = [root] + neighbours.prefix(DiagramModelBuilder.neighbourLimit)
        var choice = choice
        var furtherChildCount = 0
        if let parent {
            furtherChildCount = choice.add(children: DiagramModelBuilder.children(of: parent, in: touching), besides: first)
        }
        let nearest = choice.tables(after: first)
        let omitted = DiagramModelBuilder.tables(neighbours, besides: first + nearest)
        func reading(of tables: [TableRef], keys: [ForeignKeyConstraint], details: [TableDetail] = [], unread: DiagramTableState) -> DiagramReading {
            let model = DiagramModelBuilder.model(of: tables, details: details, keys: keys, unread: unread)
            return DiagramReading(
                root: rootID, choice: choice, model: model, omittedTables: omitted, furtherChildCount: furtherChildCount,
                unnamedParentCount: model.unnamedParentCount
            )
        }
        await report(reading(of: nearest, keys: touching, unread: .loading), .columns(tableCount: nearest.count))

        let own = try await catalog.keys(.from(nearest))
        let merged = DiagramModelBuilder.merge(touching: touching, own: own)
        // The parent of a key that led here through a copy on a partition.
        let parents = DiagramModelBuilder.tables(merged.partitionedParents.values, besides: nearest)
            .filter { !choice.removed.contains(DiagramNodeID($0)) }
        let shown = nearest + parents
        let ofParents = parents.isEmpty ? [] : try await catalog.keys(.from(parents))
        var result = reading(of: shown, keys: merged.keys + ofParents, unread: .loading)
        result.partitionedRoot = merged.partitionedParents[rootID]?.name
        await report(result, .columns(tableCount: shown.count))

        let details = try await catalog.details(of: shown)
        let partitionedRoot = result.partitionedRoot
        result = reading(of: shown, keys: merged.keys + ofParents, details: details, unread: catalog.absence)
        result.partitionedRoot = partitionedRoot
        // The table was listed, so the account could see it a moment ago.
        if let index = result.model.tables.firstIndex(where: { $0.id == rootID }), result.model.tables[index].state == .noAccess {
            result.model.tables[index].state = .missing
        }
        return result
    }
}
