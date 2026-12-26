import BerryDriverKit

/// The settings of the session that a backup file has changed so far. The
/// file puts them back at its end, which a restore that stops at an error or
/// is cancelled never reaches: the session would go on without the check of
/// foreign keys on MySQL, for example, and it is the one the user works on.
public struct RestoredSettings: Sendable {
    private let settings: SchemaDump.SessionSettings?
    private var isChanged = false
    /// SQL Server keeps IDENTITY_INSERT on until it is told otherwise.
    private var identityInsertOff: String?

    public init(for session: Session) {
        self.init(settings: (session.introspector as? any SchemaDumping)?.restoreSettings)
    }

    init(settings: SchemaDump.SessionSettings?) {
        self.settings = settings
    }

    /// Call for each statement of the file that ran. `sql` may start with
    /// the comments before it.
    public mutating func didRun(_ sql: String) {
        if let settings {
            if let last = settings.puttingBack.last, sql.hasSuffix(last) { isChanged = false }
            // After the check above, since it can be the same statement.
            if sql.hasSuffix(settings.saving) { isChanged = true }
        }
        let line = sql.split(whereSeparator: \.isNewline).last ?? ""
        guard line.hasPrefix("SET IDENTITY_INSERT ") else { return }
        identityInsertOff = line.hasSuffix(" ON") ? line.dropLast(2) + "OFF" : nil
    }

    /// The statements that undo what is still changed.
    var pending: [String] {
        (identityInsertOff.map { [$0] } ?? []) + (isChanged ? settings?.puttingBack ?? [] : [])
    }

    /// Puts back what the file has not. Nothing is reported: what fails here
    /// is on a connection that is gone, and its settings with it.
    public func putBack(on session: Session, authorization: WriteAuthorization) async {
        let statements = pending
        guard !statements.isEmpty else { return }
        // A task of its own, since a cancelled one runs no statement.
        await Task {
            for sql in statements {
                do {
                    for try await _ in QueryService.execute(
                        sql, on: session, autoLimit: nil, recordHistory: false, authorization: authorization
                    ) {}
                } catch {}
            }
        }.value
    }
}
