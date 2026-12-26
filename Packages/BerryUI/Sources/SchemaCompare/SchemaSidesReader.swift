import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation
import Synchronization

/// Reads the two sides of a schema comparison, each on a connection opened
/// for it and closed after it. Statements of the user, an open transaction
/// and a harvest are on others and do not wait for this one. It sends catalog
/// queries only.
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
        let own = OwnSessions()
        var isDone = false
        defer {
            let (sessions, isCut, manager) = (own.end(), !isDone, self.manager)
            Task {
                for session in sessions {
                    if isCut { session.connection.cancelCurrentQuery() }
                    await manager.close(session.id)
                }
                withExtendedLifetime((source.tokens, target.tokens)) {}
            }
        }
        let opened = try await Self.both { side -> Opened in
            try await open(side == .source ? source : target, in: own)
        }
        // MariaDB and MySQL have one driver, so only the servers can tell.
        guard opened.source.engine == opened.target.engine else {
            throw SchemaComparison.Failure.differentEngines(opened.source.engine, opened.target.engine)
        }
        let sides = try await Self.both { side -> SchemaSnapshot in
            let (one, schemas) = side == .source ? (opened.source, source.schemas) : (opened.target, target.schemas)
            let reader = SchemaSnapshotReader(introspector: one.introspector, engine: one.engine, version: one.version)
            return try await DiagramReader.answer(within: nil) {
                try await reader.read(schemas: schemas, progress: { report(side, $0) })
            }
        }
        isDone = true
        return sides
    }

    private struct Opened: Sendable {
        let introspector: any TableRulesReading
        let engine: SchemaSnapshot.Engine
        let version: String
    }

    private func open(_ side: Side, in own: OwnSessions) async throws -> Opened {
        let manager = manager
        return try await DiagramReader.answer(within: nil) {
            let session = try await manager.open(
                side.config, profileID: side.profileID, isProduction: side.isProduction, recordHistory: false, role: .metadata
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
            return Opened(introspector: introspector, engine: engine, version: version)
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

    /// Runs `work` for both sides at once. The first failure is thrown with
    /// its side, and the other side is cancelled.
    private static func both<T: Sendable>(
        _ work: @escaping @Sendable (SchemaComparison.Side) async throws -> T
    ) async throws -> (source: T, target: T) {
        try await withThrowingTaskGroup(of: (SchemaComparison.Side, T).self) { group in
            for side in SchemaComparison.Side.allCases {
                group.addTask {
                    do {
                        return (side, try await work(side))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw SideFailure(side: side, error: error)
                    }
                }
            }
            var answers: [SchemaComparison.Side: T] = [:]
            for try await (side, answer) in group { answers[side] = answer }
            guard let source = answers[.source], let target = answers[.target] else { throw CancellationError() }
            return (source: source, target: target)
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
