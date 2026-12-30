import BerryCore
import BerryDriverKit
import BerryGraph
import BerryTunnel
import Foundation
import Synchronization

/// What one side of a pair answered.
public struct PairAnswer<Value: Sendable>: Sendable {
    /// Nil when the side failed.
    public let value: Value?
    /// Why there is no value, in words for a person. Never the words of the
    /// server, which can hold names and values. It can name a file on this
    /// Mac, so it is for the screen and not for a file.
    public let failure: String?
    /// When the reading began: what changed during it can be missing.
    public let readAt: Date

    public init(value: Value?, failure: String?, readAt: Date) {
        self.value = value
        self.failure = failure
        self.readAt = readAt
    }
}

/// Sessions for reading from two servers at once, each opened for that alone
/// and closed after it. Statements of the user, an open transaction and a
/// harvest are on others and do not wait for these.
struct PairedConnections: Sendable {
    typealias Side = SchemaComparison.Side

    /// What a session is opened with.
    struct Connection: Sendable {
        let config: ConnectionConfig
        let profileID: UUID?
        let isProduction: Bool
        /// Access to the files the connection uses, held until it is closed.
        var tokens: [AccessToken] = []
    }

    /// What stopped the work on both sides, and on which side it was.
    struct SideFailure: Error {
        let side: Side
        let error: any Error
    }

    /// A reason of the app's own, in words for the person.
    struct Refusal: LocalizedError {
        let errorDescription: String?
    }

    let manager: ConnectionManager

    /// Runs `work` and then closes the sessions it opened, in the background,
    /// where nobody waits for a server.
    func run<Value: Sendable>(holding tokens: [AccessToken], _ work: (OwnSessions) async throws -> Value) async throws -> Value {
        let own = OwnSessions()
        var isDone = false
        defer { close(own, isCut: !isDone, holding: tokens) }
        let value = try await work(own)
        isDone = true
        return value
    }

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

    /// Opens a session and makes of it what the work needs. Returns as soon as
    /// the task is cancelled, whether or not the server has answered.
    func open<Value: Sendable>(
        _ connection: Connection, in own: OwnSessions, _ prepare: @escaping @Sendable (Session) async throws -> Value
    ) async throws -> Value {
        let manager = manager
        return try await promptAnswer(of: {
            let session = try await manager.open(
                connection.config, profileID: connection.profileID, isProduction: connection.isProduction, recordHistory: false,
                role: .metadata, isAttended: false
            )
            guard own.add(session) else {
                await manager.close(session.id)
                throw CancellationError()
            }
            await MetadataConnections.boundReads(on: session.connection, driver: connection.config.driver)
            return try await prepare(session)
        })
    }

    /// Runs `work` for all sides at once. The first failure is thrown with
    /// its side, and the other side is cancelled.
    static func each<One: Sendable, T: Sendable>(
        of sides: [Side: One], _ work: @escaping @Sendable (Side, One) async throws -> T
    ) async throws -> [Side: T] {
        try await withThrowingTaskGroup(of: (Side, T).self) { group in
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
            var answers: [Side: T] = [:]
            for try await (side, answer) in group { answers[side] = answer }
            return answers
        }
    }

    /// What `work` answers on each side. A side that fails does not stop the
    /// other one. Throws only when the task is cancelled, and then at once.
    func answers<Value: Sendable>(
        of connections: [Side: Connection], _ work: @escaping @Sendable (Session) async throws -> Value
    ) async throws -> [Side: PairAnswer<Value>] {
        let found = await withTaskGroup(
            of: (Side, PairAnswer<Value>).self, returning: [Side: PairAnswer<Value>].self
        ) { group in
            for (side, connection) in connections {
                group.addTask { (side, await self.answer(of: connection, work)) }
            }
            var answers: [Side: PairAnswer<Value>] = [:]
            for await (side, answer) in group { answers[side] = answer }
            return answers
        }
        try Task.checkCancellation()
        return found
    }

    private func answer<Value: Sendable>(
        of connection: Connection, _ work: @escaping @Sendable (Session) async throws -> Value
    ) async -> PairAnswer<Value> {
        let readAt = Date()
        do {
            let value = try await run(holding: connection.tokens) { own -> Value in
                let session: Session
                do {
                    session = try await open(connection, in: own) { $0 }
                } catch {
                    throw Refusal(errorDescription: PairText.notOpened(error))
                }
                return try await promptAnswer(whileConnected: session.tunnel?.statuses(), of: { try await work(session) })
            }
            return PairAnswer(value: value, failure: nil, readAt: readAt)
        } catch {
            return PairAnswer(value: nil, failure: PairText.notRead(error, driver: connection.config.driver), readAt: readAt)
        }
    }
}

/// The sessions of one reading. One that is opened after the reading ended is
/// not taken, so that its opener closes it.
final class OwnSessions: Sendable {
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

/// Why a side of a pair has no answer. What a server or a driver says can name
/// a host, an account or a value, so of that only the kind and the code are
/// told.
enum PairText {
    static func notOpened(_ error: any Error) -> String {
        hint(for: error) ?? L("The connection could not be opened. Open it in a window to see why.")
    }

    /// What helps when SSH has a question. Nobody is asked for a password or a
    /// code here, and the SSH connection that a window has open is used.
    static func hint(for error: any Error) -> String? {
        guard error is SSHSecretNeeded || error is SSHQuestionError else { return nil }
        return L("Open this connection in a window and keep it open, then compare again.")
    }

    static func notRead(_ error: any Error, driver: DriverID) -> String {
        if let refusal = error as? PairedConnections.Refusal { return refusal.localizedDescription }
        if let refused = error as? AccessReadRefused {
            // The reader is an account with its host.
            return UserAccessText.message(for: AccessReadRefused(reader: nil, privilege: refused.privilege))
        }
        // The work can open connections of its own.
        if case DriverError.connectionFailed = error { return notOpened(error) }
        if error.isLostConnection { return L("The connection to the server was lost.") }
        if error is SideReadTimedOut { return L("The server did not answer in time.") }
        return switch RoutineGap.reason(for: error, driver: driver) {
        case .notReadYet?, .locked?: L("The server did not answer in time.")
        case let gap?: RoutineWords.reason(gap)
        case nil: RoutineWords.reason(.failed(code: nil))
        }
    }
}
