import BerryDriverKit
import os

/// The limit on the wait for a lock during one run. Nothing else may use the
/// connection while it differs, so the run has it alone.
struct LockWaitLimit: Sendable {
    let online: OnlineSchemaChange
    let session: Session
    /// Whether the limit was set for the transaction only.
    let isLocal: Bool
    private let former = OSAllocatedUnfairLock<String?>(initialState: nil)

    init(_ online: OnlineSchemaChange, on session: Session, isLocal: Bool) {
        self.online = online
        self.session = session
        self.isLocal = isLocal
    }

    /// Reads the limit that the session has. Not known, it could not be put
    /// back.
    func readFormer() async throws {
        guard let value = try await session.rowsOfTurn(online.waitQuery).first?.first?.displayString else {
            try Task.checkCancellation()
            throw DriverError.notConnected
        }
        former.withLock { $0 = value }
    }

    /// Runs `sql`, which sets the limit.
    func set(_ sql: String) async throws {
        _ = try await session.rowsOfTurn(sql)
        try Task.checkCancellation()
    }

    func putBack() async {
        // A limit of the transaction alone is over with it, unless the user
        // opened it and goes on.
        if isLocal, await session.serverTransactionState() != .open { return }
        guard let value = former.withLock({ $0 }) else { return }
        let sql = online.restoringWait(value, isLocal: isLocal, dialect: session.dialect)
        // In a task of its own: a cancelled run has to put it back too.
        await Task { _ = try? await session.rowsOfTurn(sql) }.value
    }
}

extension Session {
    /// What `sql` answers on the connection of the current task's turn, past
    /// the history and what is noted of the session's settings.
    func rowsOfTurn(_ sql: String) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in try connectionOfTurn().execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
