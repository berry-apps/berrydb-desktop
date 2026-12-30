import AppKit
import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// The engines whose rows can be read within limits.
    static func canRead(_ driver: DriverID) -> Bool {
        switch driver {
        case .sqlite, .libsql, .postgres, .mysql, .sqlserver: true
        case .redis, .dynamodb, .mongodb, .qdrant, .elasticsearch: false
        }
    }

    /// What `ReadingModel` asks, bound to the session and the store of now. The
    /// workspace is held weakly, since a reading can outlast its window for a
    /// moment.
    ///
    /// - Parameter marks: as for `Measurements.keep`.
    func readingWork(for reading: TableReading, _ marks: RelationshipCheck.Marks? = nil) -> ReadingModel.Work {
        guard let session else {
            return ReadingModel.Work(
                driver: .sqlite, cost: { throw DriverError.notConnected }, run: { _, _, _ in AsyncStream { $0.finish() } }
            )
        }
        let reader = BoundedReader(session: session), store = measurements(in: reading.table.catalog), table = reading.table
        var work = ReadingModel.Work(
            driver: session.config.driver, cost: { try await reading.cost(on: session) },
            run: { reader.run(reading, as: $0, within: $1, from: $2) }
        )
        work.place = AlertWritePrompter.location(of: WriteTarget(session: session))
        work.isProduction = { [weak self] in session.isProduction || self?.isProductionSession == true }
        work.isTransactionOpen = { [weak self] in self?.transaction.isActive ?? false }
        work.pause = { await reader.pause() }
        work.closeConnection = { await session.closeReadingConnection() }
        work.columns = { [weak self] in
            guard let self, let objects = self.objectReader() else { return nil }
            defer { self.releaseObjectConnections() }
            return try? await objects.detail(table, .apart).columns
        }
        if let store {
            // The connection can be gone by the end.
            let profileID = activeProfileID
            work.keep = { [weak self] result, columns in
                let isKept = (try? await offMainActor { try store.keep(result, of: reading, columns: columns, marks: marks) }) == true
                // No check looks at how many rows there are.
                if isKept, reading.measures.contains(where: { $0 != .rows }) { self?.noteRowsCounted(of: profileID) }
                return isKept
            }
        }
        work.ask = { await ReadingQuestion.ask($0, in: NSApp?.keyWindow ?? NSApp?.mainWindow) }
        work.list = { [weak self] item, untilOver in
            self?.runningWork.start(item) { _ in
                // Cancelled, the task that takes the results would not hear
                // how far the reading came.
                await withTaskCancellationHandler { await untilOver() } onCancel: { Task { await reader.pause() } }
            }
        }
        work.say = { NSAccessibility.announce($0) }
        work.isPrivate = session.hasPrivateDatabase
        let statement = "SELECT count(*) FROM \(session.dialect.qualifiedName(of: table));"
        work.openStatement = { [weak self] in self?.openServerStatement(statement) }
        return work
    }

    /// Every window with the findings of this connection gets those of the rows
    /// anew.
    private func noteRowsCounted(of profileID: UUID?) {
        for window in windowsOnTheStore where window.activeProfileID == profileID { window.takeRowsCounted() }
    }

    /// Lets the checks look at what was counted. While a check is open in
    /// Insights they wait until it is closed: a finding that ends with the
    /// count would take the panel with it, and a new one would move the rows
    /// under the hand of the person. The panel has the numbers meanwhile.
    func takeRowsCounted() {
        hasLateCount = relationshipRows.open != nil
        if !hasLateCount { measurementsRevision += 1 }
    }

    /// The stored numbers of the tables of a database. Nil where none can be
    /// kept: without a saved connection, and where nobody could tell the
    /// tables of several databases apart.
    ///
    /// - Parameter database: as in `TableRef.catalog`; nil for the one that is
    ///   open.
    public func measurements(in database: String?) -> Measurements? {
        guard let target = annotationTarget(in: database), let place = connectionPlace else { return nil }
        return Measurements(store: target.store, profileID: target.profile.id, catalog: target.catalog, placeFingerprint: place)
    }

    /// Those of one table, for its page. Nil when they cannot be read.
    func countedRows(of object: SchemaObject) async -> [Measurements.Kept]? {
        guard let store = measurements(in: object.catalog) else { return nil }
        let table = object.ref
        return try? await offMainActor { try store.kept(of: table).filter { $0.number.measure == .rows } }
    }

    /// Counts the rows of the object of `state`. Nil for an engine without
    /// statements for that.
    func newRowCount(for state: ObjectTabState) -> ReadingModel? {
        guard let session, Self.canRead(session.config.driver) else { return nil }
        let reading = TableReading(table: state.object.ref, measures: [.rows])
        var work = readingWork(for: reading)
        // The page can have a window of its own.
        let id = WorkspaceTab.object(state).id, open = work.openStatement
        work.openStatement = { [weak self] in self?.open(from: id) { open?() } }
        return ReadingModel(reading, work: work)
    }
}
