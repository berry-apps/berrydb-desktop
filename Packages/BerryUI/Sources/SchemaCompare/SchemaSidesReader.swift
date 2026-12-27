import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import BerryTunnel
import Foundation
import Synchronization

/// Reads the sides of a schema comparison that are a server, each on a
/// connection opened for it and closed after it. Statements of the user, an
/// open transaction and a harvest are on others and do not wait for this one.
/// It sends catalog queries only.
struct SchemaSidesReader: Sendable {
    struct Side: Sendable {
        let config: ConnectionConfig
        let profileID: UUID?
        let isProduction: Bool
        /// Nil for all.
        let schemas: [String]?
        /// Access to the files the connection uses, held until it is closed.
        var tokens: [AccessToken] = []
    }

    /// What stopped the comparison, and on which side.
    struct SideFailure: Error {
        let side: SchemaComparison.Side
        let error: any Error
    }

    /// A reason of the app's own, in words for the person.
    struct Refusal: LocalizedError {
        let errorDescription: String?
    }

    typealias Report = @Sendable (SchemaComparison.Side, SchemaSnapshotReader.Progress) -> Void

    let manager: ConnectionManager

    /// Returns as soon as one side fails or the task is cancelled, whether or
    /// not a server stops its statement: the drivers for SQL Server and MySQL
    /// do not cancel the statement of an introspector. The connections are
    /// then closed in the background.
    func read(source: Side, target: Side, report: @escaping Report) async throws -> (source: SchemaSnapshot, target: SchemaSnapshot) {
        let answers = try await read([.source: source, .target: target], report: report)
        guard let one = answers[.source], let other = answers[.target] else { throw CancellationError() }
        return (source: one, target: other)
    }

    /// Reads one side or both.
    ///
    /// - Parameter readsListed: whether they are compared with the past or
    ///   saved in a file, which takes the form of the schema history too.
    func read(
        _ sides: [SchemaComparison.Side: Side], readsListed: Bool = false, report: @escaping Report
    ) async throws -> [SchemaComparison.Side: SchemaSnapshot] {
        let own = OwnSessions()
        var isDone = false
        defer { close(own, isCut: !isDone, holding: sides.values.flatMap(\.tokens)) }
        let opened = try await Self.each(of: sides) { _, side -> Opened in try await open(side, in: own) }
        // MariaDB and MySQL have one driver, so only the servers can tell.
        if let one = opened[.source]?.engine, let other = opened[.target]?.engine, one != other {
            throw SchemaComparison.Failure.differentEngines(one, other)
        }
        let snapshots = try await Self.each(of: opened) { side, one -> SchemaSnapshot in
            let schemas = sides[side]?.schemas
            let reader = SchemaSnapshotReader(
                introspector: one.introspector, engine: one.engine, version: one.version, readsListed: readsListed
            )
            return try await Self.answer(whileConnected: one.tunnel?.statuses()) {
                try await reader.read(schemas: schemas, progress: { report(side, $0) })
            }
        }
        isDone = true
        return snapshots
    }

    /// Reads some tables and views of one side once more, or all with nil, as
    /// they are now, and the design of those of `tables`. The designs come
    /// first: when the objects are then what they were, so is each design.
    func readAgain(_ side: Side, watched: Set<SchemaObjectKey>?, tables: [SchemaObjectKey]) async throws -> SchemaScriptTarget {
        let own = OwnSessions()
        var isDone = false
        defer { close(own, isCut: !isDone, holding: side.tokens) }
        let opened = try await open(side, in: own)
        let reader = SchemaSnapshotReader(introspector: opened.introspector, engine: opened.engine, version: opened.version)
        let found = try await Self.answer(whileConnected: opened.tunnel?.statuses()) { () async throws -> SchemaScriptTarget in
            var designs: [SchemaObjectKey: TableDesign] = [:]
            for key in tables {
                try Task.checkCancellation()
                designs[key] = try await TableDesign.load(TableRef(database: key.database, name: key.name), from: opened.introspector)
            }
            return SchemaScriptTarget(objects: try await reader.read(named: watched), designs: designs)
        }
        isDone = true
        return found
    }

    /// In the background, where nobody waits for a server.
    private func close(_ own: OwnSessions, isCut: Bool, holding tokens: [AccessToken]) {
        let (sessions, manager) = (own.end(), self.manager)
        Task {
            for session in sessions {
                if isCut { session.connection.cancelCurrentQuery() }
                await manager.close(session.id)
            }
            withExtendedLifetime(tokens) {}
        }
    }

    private struct Opened: Sendable {
        let introspector: any TableRulesReading
        let engine: SchemaSnapshot.Engine
        let version: String
        let tunnel: SSHTunnel?
    }

    /// What `work` answers, unless the SSH connection drops before: nobody
    /// gives a comparison another connection, and one that is back later does
    /// not have what was being read. `statuses` is nil without a tunnel.
    static func answer<T: Sendable>(
        whileConnected statuses: AsyncStream<SSHTunnelStatus>?, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard let statuses else { return try await DiagramReader.answer(within: nil, work) }
        return try await withThrowingTaskGroup(of: T?.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await DiagramReader.answer(within: nil, work) }
            group.addTask {
                for await status in statuses where !status.isConnected { throw DriverError.interrupted }
                return nil
            }
            for try await answer in group {
                if let answer { return answer }
            }
            throw CancellationError()
        }
    }

    private func open(_ side: Side, in own: OwnSessions) async throws -> Opened {
        let manager = manager
        return try await DiagramReader.answer(within: nil) {
            let session = try await manager.open(
                side.config, profileID: side.profileID, isProduction: side.isProduction, recordHistory: false, role: .metadata,
                isAttended: false
            )
            guard own.add(session) else {
                await manager.close(session.id)
                throw CancellationError()
            }
            let driver = side.config.driver
            await MetadataConnections.boundReads(on: session.connection, driver: driver)
            let version = try await Self.version(of: session.connection, driver: driver)
            guard let engine = SchemaSnapshot.Engine(driver: driver, version: version),
                  let introspector = session.connection.introspector as? any TableRulesReading else {
                throw Refusal(errorDescription: L("The schema of this kind of database cannot be compared."))
            }
            return Opened(introspector: introspector, engine: engine, version: version, tunnel: session.tunnel)
        }
    }

    private static func version(of connection: any DriverConnection, driver: DriverID) async throws -> String {
        let query: String
        switch driver {
        case .postgres: query = "SHOW server_version"
        case .mysql: query = "SELECT VERSION()"
        case .sqlite, .libsql: query = "SELECT sqlite_version()"
        case .sqlserver: query = "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion'))"
        case .redis, .dynamodb, .mongodb, .qdrant, .elasticsearch: return ""
        }
        var version = ""
        for try await event in connection.execute(query) {
            if case .rows(let rows) = event, case .text(let text)? = rows.first?.first { version = text }
        }
        return version
    }

    /// Runs `work` for all sides at once. The first failure is thrown with
    /// its side, and the other side is cancelled.
    private static func each<One: Sendable, T: Sendable>(
        of sides: [SchemaComparison.Side: One], _ work: @escaping @Sendable (SchemaComparison.Side, One) async throws -> T
    ) async throws -> [SchemaComparison.Side: T] {
        try await withThrowingTaskGroup(of: (SchemaComparison.Side, T).self) { group in
            for (side, one) in sides {
                group.addTask {
                    do {
                        return (side, try await work(side, one))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw SideFailure(side: side, error: error)
                    }
                }
            }
            var answers: [SchemaComparison.Side: T] = [:]
            for try await (side, answer) in group { answers[side] = answer }
            return answers
        }
    }
}

/// The sessions of one comparison. One that is opened after the comparison
/// ended is not taken, so that its opener closes it.
private final class OwnSessions: Sendable {
    private let state = Mutex<(open: [Session], isOver: Bool)>(([], false))

    func add(_ session: Session) -> Bool {
        state.withLock { state in
            guard !state.isOver else { return false }
            state.open.append(session)
            return true
        }
    }

    func end() -> [Session] {
        state.withLock { state in
            state.isOver = true
            defer { state.open = [] }
            return state.open
        }
    }
}
