import BerryCore
import BerryDiagram
import BerryDriverKit
import Foundation
import Observation

/// What was read for the diagram of one table and those next to it.
struct DiagramReading: Sendable, Equatable {
    enum Interruption: Sendable, Equatable {
        case stopped
        /// The reason, for a person to read.
        case failed(String)
    }

    let root: DiagramNodeID
    /// The table and its neighbours. A table that was not read has a card
    /// that says so, so that no part of an unfinished diagram looks finished.
    var model: DiagramModel
    /// The tables next to the root that are left out, beyond the limit.
    var omittedTableCount = 0
    /// The keys on the diagram whose parent the server does not name.
    var unnamedParentCount = 0
    /// The table the root is a partition of, when the keys that lead to the
    /// root were declared for that one.
    var partitionedRoot: String?
    var readAt = Date()
    /// Why the reading ended early. Nil when it is complete.
    var interruption: Interruption?
}

/// Reads the diagram of one table. The state changes on the main actor; the
/// reads and everything whose time grows with the number of keys do not run
/// there.
@MainActor
@Observable
final class DiagramLoader {
    enum Progress: Sendable, Equatable {
        case keys
        case columns(tableCount: Int)
    }

    /// The table with the database it was listed in, the one its keys and
    /// columns are read from.
    let table: SchemaObject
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

    init(table: SchemaObject, session: Session, reader: DiagramReader, after release: Task<Void, Never>? = nil) {
        self.table = table
        self.session = session
        self.reader = reader
        self.release = release
        latest = Self.nothingRead(of: table)
    }

    /// The table alone, waiting for its columns.
    var placeholder: DiagramReading { Self.nothingRead(of: table) }

    private static func nothingRead(of table: SchemaObject) -> DiagramReading {
        let root = DiagramModelBuilder.ref(of: table)
        return DiagramReading(
            root: DiagramNodeID(root),
            model: DiagramModelBuilder.model(of: [root], details: [], keys: [], unread: .loading)
        )
    }

    /// Reads from the beginning, unless a reading is under way.
    func start() {
        guard progress == nil else { return }
        progress = .keys
        latest = Self.nothingRead(of: table)
        let (table, session, reader, release) = (table, session, reader, release)
        work = Task { [weak self] in
            await release?.value
            do {
                let reading = try await Self.read(table, for: session, with: reader) { reading, progress in
                    self?.note(reading, progress)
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

    /// Three reads. The keys around the table say which tables are shown.
    /// The keys those tables have come next, since the first read leaves out
    /// a key between two neighbours. The columns come last, so a diagram
    /// without all of its lines never has columns on its cards that make it
    /// look complete.
    private nonisolated static func read(
        _ table: SchemaObject, for session: Session, with reader: DiagramReader,
        report: @escaping @MainActor @Sendable (DiagramReading, Progress) -> Void
    ) async throws -> DiagramReading {
        func keys(_ reach: ForeignKeyReach) async throws -> [ForeignKeyConstraint] {
            try await reader.read(for: session, database: table.catalog) { try await $0.foreignKeyConstraints(reach) }
        }
        let root = DiagramModelBuilder.ref(of: table)
        let rootID = DiagramNodeID(root)
        let touching = try await keys(.touching([root]))
        let neighbours = DiagramModelBuilder.neighbours(of: root, in: touching)
        let nearest = [root] + neighbours.prefix(DiagramModelBuilder.neighbourLimit)
        let omitted = neighbours.count + 1 - nearest.count
        await report(
            reading(of: nearest, root: rootID, omitting: omitted, keys: touching, unread: .loading), .columns(tableCount: nearest.count)
        )

        let own = try await keys(.from(nearest))
        let merged = DiagramModelBuilder.merge(touching: touching, own: own)
        // The parent of a key that led here through a copy on a partition.
        let parents = DiagramModelBuilder.tables(merged.partitionedParents.values, besides: nearest)
        let shown = nearest + parents
        let ofParents = parents.isEmpty ? [] : try await keys(.from(parents))
        var result = reading(of: shown, root: rootID, omitting: omitted, keys: merged.keys + ofParents, unread: .loading)
        result.partitionedRoot = merged.partitionedParents[rootID]?.name
        await report(result, .columns(tableCount: shown.count))

        var details = try await reader.read(for: session, database: table.catalog) { try await $0.tableDetails(shown) }
        if [.sqlite, .libsql].contains(session.config.driver) { details = details.map(DiagramModelBuilder.markingRowID) }
        let partitionedRoot = result.partitionedRoot
        result = reading(
            of: shown, root: rootID, omitting: omitted, keys: merged.keys + ofParents, details: details,
            unread: absence(on: session.config.driver)
        )
        result.partitionedRoot = partitionedRoot
        // The table was listed, so the account could see it a moment ago.
        if let index = result.model.tables.firstIndex(where: { $0.id == rootID }), result.model.tables[index].state == .noAccess {
            result.model.tables[index].state = .missing
        }
        return result
    }

    private nonisolated static func reading(
        of tables: [TableRef], root: DiagramNodeID, omitting omitted: Int, keys: [ForeignKeyConstraint],
        details: [TableDetail] = [], unread: DiagramTableState
    ) -> DiagramReading {
        let model = DiagramModelBuilder.model(of: tables, details: details, keys: keys, unread: unread)
        return DiagramReading(
            root: root, model: model, omittedTableCount: omitted,
            unnamedParentCount: model.relationships.count(where: { !$0.constraint.isTargetKnown })
        )
    }

    /// Why a table that a key names has no columns. MySQL and MariaDB name
    /// the parent of a key also to an account that may not read it. On the
    /// other engines a named table that is not found is gone, or on SQLite
    /// was never made.
    private nonisolated static func absence(on driver: DriverID) -> DiagramTableState {
        driver == .mysql ? .noAccess : .missing
    }
}
