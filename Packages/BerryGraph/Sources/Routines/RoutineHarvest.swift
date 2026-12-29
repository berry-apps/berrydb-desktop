import BerryCore
import BerryDriverKit
import BerryStore
import Foundation

/// Why routines are read. Apart from `HarvestReason`, which also decides how
/// tables are read.
public enum RoutineReadingReason: Sendable {
    /// A connection was opened. Reads nothing when the list was read within
    /// the hour and every text once.
    case opened
    /// Something was changed that can be a routine. Reads the list, and the
    /// texts that the list tells to be other ones.
    case changed
    /// A person asked for it. Reads every text.
    case asked
}

public enum RoutineReadingOutcome: Sendable, Equatable {
    /// Nothing was sent: the routines were read lately, the tables were not
    /// read yet, or nothing is kept of this connection.
    case notNeeded
    /// `isComplete` is false when a part has to wait for the next reading,
    /// because of a lock, of an error, or of the time that a reading may take.
    case read(isComplete: Bool)
    /// No second connection could be opened, or it would not see the same
    /// database. The one of the session is never used in its place.
    case noConnection
    /// What was read until then is kept.
    case cancelled
    case failed(HarvestErrorCode)
}

/// Reads routines after the tables, one connection of the app at a time, on a
/// connection of its own.
///
/// Nothing is stored of a production connection, so it is not read here.
/// `RoutineCatalog.read(on:scope:details:progress:)` reads one without
/// storing.
public actor RoutineHarvest {
    private let store: BerryStore
    /// Apart from the gate of the tables, so that a slow text holds up no
    /// table.
    private let gate: HarvestPassGate
    private let limits: RoutinePass.Limits
    private let clock: RoutinePass.Clock
    private let late = LateRoutines()
    private var running: [UUID: [UUID: Task<RoutineReadingOutcome, Never>]] = [:]

    public init(store: BerryStore) {
        self.init(store: store, limits: .init(), clock: .system)
    }

    init(store: BerryStore, limits: RoutinePass.Limits, clock: RoutinePass.Clock) {
        self.store = store
        self.gate = HarvestPassGate(limit: 1)
        self.limits = limits
        self.clock = clock
    }

    /// Reads the routines of `session` into the store.
    ///
    /// - Parameters:
    ///   - profile: the one that `session` was opened with.
    ///   - connections: of purpose `metadata` and used for nothing else. The
    ///     connection is closed when the reading ends.
    ///   - tables: reads the tables of the same connection. The routines wait
    ///     until it is done, since the names in their texts are looked up
    ///     among the tables.
    @discardableResult
    public func read(
        _ profile: ConnectionProfile, on session: Session, reason: RoutineReadingReason, connections: MetadataConnections,
        tables: HarvestCoordinator, progress: @escaping @Sendable (RoutineCatalog.Step) async -> Void = { _ in }
    ) async -> RoutineReadingOutcome {
        let requestedAt = clock.now(), limits = limits, clock = clock
        let place = profile.placeFingerprint(database: session.config.database)
        return await run(profile, on: session, connections: connections, tables: tables, progress: progress) { state in
            RoutinePass.isDue(reason, state: state, place: place, requestedAt: requestedAt, now: clock.now(), limits: limits)
        } work: { pass, state in
            try await pass.read(reason, state: state)
        }
    }

    /// Reads what the server tells about single routines, where the engine has
    /// a statement for it. Can be cancelled between two routines and keeps
    /// what it has read.
    ///
    /// - Parameter routines: nil for all whose details are not known yet.
    @discardableResult
    public func readDetails(
        _ profile: ConnectionProfile, on session: Session, of routines: [RoutineID]?, connections: MetadataConnections,
        tables: HarvestCoordinator, progress: @escaping @Sendable (RoutineCatalog.Step) async -> Void = { _ in }
    ) async -> RoutineReadingOutcome {
        await run(profile, on: session, connections: connections, tables: tables, progress: progress) { state in
            state.routinesFrom != nil
        } work: { pass, state in
            try await pass.readDetails(of: routines, state: state)
        }
    }

    /// Stops the readings of a connection and returns once they write nothing
    /// any more. A statement that the server does not stop can still run on
    /// their connection.
    public func cancel(profileID: UUID) async {
        let tasks = running[profileID].map { Array($0.values) } ?? []
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
    }

    private func run(
        _ profile: ConnectionProfile, on session: Session, connections: MetadataConnections, tables: HarvestCoordinator,
        progress: @escaping @Sendable (RoutineCatalog.Step) async -> Void, isDue: @escaping @Sendable (SchemaGraphStateRecord) -> Bool,
        work: @escaping @Sendable (RoutinePass, SchemaGraphStateRecord) async throws -> Bool
    ) async -> RoutineReadingOutcome {
        // Asked before a connection is opened. Which kinds of database have
        // routines, the type of the driver tells without a statement.
        guard !session.isProduction, !profile.isProduction, session.connection.introspector is any RoutineReading else { return .notNeeded }
        let reading = Reading(
            store: store, profile: profile, session: session, connections: connections, tables: tables, gate: gate, limits: limits,
            clock: clock, late: late, progress: progress, isDue: isDue, work: work
        )
        let id = UUID()
        let task = Task { await reading.run() }
        running[profile.id, default: [:]][id] = task
        let outcome = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        running[profile.id]?[id] = nil
        if running[profile.id]?.isEmpty == true { running[profile.id] = nil }
        return outcome
    }
}

/// One reading from its turn to the end of its connection.
private struct Reading: Sendable {
    /// How long the server may take to accept the second connection.
    static let connectTime: Duration = .seconds(30)

    struct NoConnection: Error {}
    struct TablesTakeLonger: Error {}

    let store: BerryStore
    let profile: ConnectionProfile
    let session: Session
    let connections: MetadataConnections
    let tables: HarvestCoordinator
    let gate: HarvestPassGate
    let limits: RoutinePass.Limits
    let clock: RoutinePass.Clock
    let late: LateRoutines
    let progress: @Sendable (RoutineCatalog.Step) async -> Void
    let isDue: @Sendable (SchemaGraphStateRecord) -> Bool
    let work: @Sendable (RoutinePass, SchemaGraphStateRecord) async throws -> Bool

    func run() async -> RoutineReadingOutcome {
        do {
            try await untilTablesAreRead()
            try await gate.enter(profileID: profile.id)
        } catch {
            return .cancelled
        }
        let outcome = await readInTurn()
        await gate.leave(profileID: profile.id)
        return outcome
    }

    /// Ends with its task, which `waitUntilIdle` alone does not.
    private func untilTablesAreRead() async throws {
        let tables = tables, id = profile.id
        try await promptAnswer(of: { await tables.waitUntilIdle(profileID: id) })
    }

    /// The same, for no longer than `most`: this reading has its turn, and the
    /// others wait for it.
    private func areTablesRead(within most: Duration) async throws -> Bool {
        let tables = tables, id = profile.id
        if await tables.isIdle(profileID: id) { return true }
        guard most > .zero else { return false }
        do {
            try await promptAnswer(unless: {
                try await clock.wait(most)
                throw TablesTakeLonger()
            }, of: { await tables.waitUntilIdle(profileID: id) })
            return true
        } catch is TablesTakeLonger {
            return false
        }
    }

    private func readInTurn() async -> RoutineReadingOutcome {
        let state: SchemaGraphStateRecord?
        do { state = try store.schemaGraphState(profileID: profile.id) } catch { return .failed(.storeWriteFailed) }
        // Without the tables no name in a text is known.
        guard let state, state.lastCheckedAt != nil, isDue(state) else { return .notNeeded }
        // Another connection sees neither a database in memory nor a
        // temporary one.
        guard !session.hasPrivateDatabase else { return .noConnection }
        do {
            let isComplete = try await onOwnConnection { reader in
                let pass = RoutinePass(
                    store: store, profile: profile, database: session.config.database,
                    source: RoutineSource(reader: reader, driver: session.config.driver, uptime: clock.uptime), limits: limits, clock: clock,
                    late: late,
                    areTablesRead: { try await areTablesRead(within: $0) }, progress: progress
                )
                return try await work(pass, state)
            }
            let connections = connections, id = session.id
            _ = await boundedAnswer(within: limits.ending) { await connections.discard(sessionID: id) }
            return .read(isComplete: isComplete)
        } catch {
            // Its last statement can still run, and closing would wait for it.
            await connections.abandon(sessionID: session.id)
            if Task.isCancelled { return .cancelled }
            return switch error {
            case is NoConnection: .noConnection
            case is RoutinePass.StoreFailure: .failed(.storeWriteFailed)
            case let error as RoutinePass.NoAnswer: error.isListed ? .read(isComplete: false) : .failed(.timeout)
            default: HarvestPass.code(for: error) == .cancelled ? .cancelled : .failed(HarvestPass.code(for: error))
            }
        }
    }

    /// Ends when the task is cancelled, the session closes or the tunnel
    /// drops, without waiting for the statement: not every driver can stop one
    /// of the catalog. What `body` still stores then is waited for.
    private func onOwnConnection(_ body: @escaping @Sendable (any RoutineReading) async throws -> Bool) async throws -> Bool {
        let session = session, connections = connections, hasEnded = FirstAnswer<Void>()
        try session.gate.requireOpen()
        let read: @Sendable () async throws -> Bool = {
            defer { hasEnded.give(()) }
            let connection: any DriverConnection
            do {
                connection = try await connections.connection(for: session, within: Self.connectTime)
            } catch {
                throw NoConnection()
            }
            guard let reader = connection.introspector as? any RoutineReading else { throw NoConnection() }
            try Task.checkCancellation()
            do {
                return try await withTaskCancellationHandler {
                    try await body(reader)
                } onCancel: {
                    connection.cancelCurrentQuery()
                }
            } catch let error as RoutinePass.NoAnswer {
                connection.cancelCurrentQuery()
                throw error
            }
        }
        do {
            return try await promptAnswer(unless: {
                await session.gate.untilClosed()
                throw DriverError.notConnected
            }, of: {
                try await promptAnswer(whileConnected: session.tunnel?.statuses(), of: read)
            })
        } catch {
            _ = await boundedAnswer(within: limits.ending) { await hasEnded.value() }
            throw error
        }
    }
}
