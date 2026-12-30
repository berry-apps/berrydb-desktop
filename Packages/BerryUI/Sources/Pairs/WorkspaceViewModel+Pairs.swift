import BerryCore
import BerryGraph
import BerryStore
import Foundation

extension WorkspaceViewModel {
    /// Runs `work` on each side at once, on a session opened for it alone and
    /// closed after it. One side that fails does not stop the other: what was
    /// read stays, and the failed side says why it was not. One side alone can
    /// be read again. Throws only when the task is cancelled.
    ///
    /// Neither side is asked for a password or a code, and the engines are not
    /// compared: MySQL and MariaDB have one driver, so only `work` can tell.
    ///
    /// The caller cancels when its tab closes. On PostgreSQL only reads in a
    /// catalog scope have a time limit.
    public func readPair<Value: Sendable>(
        _ sides: [SchemaComparison.Side: ConnectionProfile], _ work: @escaping @Sendable (Session) async throws -> Value
    ) async throws -> [SchemaComparison.Side: PairAnswer<Value>] {
        var ready: [SchemaComparison.Side: PairedConnections.Connection] = [:]
        var answers: [SchemaComparison.Side: PairAnswer<Value>] = [:]
        // One after the other, since the Keychain can ask the person for each.
        for side in SchemaComparison.Side.allCases {
            guard let profile = sides[side] else { continue }
            do {
                ready[side] = try await prepared(profile)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // No server was asked yet, so none of its words are in it.
                answers[side] = PairAnswer(value: nil, failure: error.localizedDescription, readAt: Date())
            }
        }
        let read = try await PairedConnections(manager: connectionManager).answers(of: ready, work)
        return answers.merging(read) { _, last in last }
    }

    /// What a session of its own for a saved connection is opened with. The
    /// saved profile is left as it is, also when a bookmark was renewed: the
    /// next connect does that.
    func prepared(_ saved: ConnectionProfile) async throws -> PairedConnections.Connection {
        let profile = try await verified(saved)
        let secrets = await storedSecrets(of: profile)
        try Task.checkCancellation()
        switch ProfileFileAccess.open(profile) {
        case let .success(access):
            if let missing = SSHConfigAccess.missing(for: access.effective) {
                throw PairedConnections.Refusal(errorDescription: missing.message(for: profile))
            }
            return PairedConnections.Connection(
                config: secrets.config(for: access.effective), profileID: profile.id, isProduction: profile.isProduction,
                tokens: access.tokens
            )
        case let .failure(needed):
            let reason = L("BerryDB needs permission to open \(needed.lastPath). Open this connection once and choose the file again.")
            throw PairedConnections.Refusal(errorDescription: reason)
        }
    }
}
