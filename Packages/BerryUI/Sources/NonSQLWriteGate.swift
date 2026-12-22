import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryKeyValueKit
import Foundation

/// A write that reached a connection without an approval covering it. The
/// description is what a sheet shows when its confirmation was declined.
struct WriteNotApprovedError: LocalizedError, Equatable {
    var errorDescription: String? {
        String(localized: "Not confirmed. Nothing was changed.", bundle: berryModuleBundle)
    }
}

/// The one path to a document, vector or search connection's writes. Every
/// write is classified, approved by `ProtectionGate` under the policy SQL
/// statements use, and runs only against a `WriteAuthorization` that covers
/// it, so no caller reaches `DataSourceConnection.write`, `createCollection`,
/// `createUser` or `dropUser` on its own.
enum DataSourceWriteGate {
    static func policy(for session: DataSourceSession) -> ProtectionPolicy {
        ProtectionPolicy(isProduction: session.isProduction, softDeletionConfirms: QueryService.confirmsDataDeletion)
    }

    /// These sessions keep no database name, so a typed confirmation that
    /// names no single object asks for the connection's name.
    static func target(for session: DataSourceSession) -> WriteTarget {
        WriteTarget(sessionID: session.id, connectionName: session.displayName, databaseName: nil, driver: nil)
    }

    // MARK: Classification

    static func operations(for change: DataSourceChangeSet, kind: DataSourceKind) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classify(change, display: DataSourceCommandPreview.render(change, kind: kind))
    }

    static func createCollectionOperations(
        _ ref: CollectionRef, options: BerryDocument, kind: DataSourceKind
    ) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classifyCreateCollection(
            display: DataSourceCommandPreview.renderCreateCollection(ref, options: options, kind: kind)
        )
    }

    /// The password is not part of the operation: the gate, its dialog and
    /// the approval itself see only the masked command.
    static func createUserOperations(username: String, roles: [String]) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classifyCreateUser(
            display: DataSourceUserCommandPreview.render(username: username, roles: roles)
        )
    }

    static func dropUserOperations(username: String) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classifyDropUser(
            username: username, display: DataSourceUserCommandPreview.renderDrop(username: username)
        )
    }

    /// What one request for `changes` asks for, for a surface that shows
    /// the request before the gate is asked, such as the assistant's
    /// approval card. The soft deletion switch is not applied, so the card
    /// still names the risk.
    static func level(for changes: [DataSourceChangeSet], on session: DataSourceSession) -> DangerLevel {
        ProtectionGate.level(
            for: changes.map { operations(for: $0, kind: session.kind) },
            policy: ProtectionPolicy(isProduction: session.isProduction, softDeletionConfirms: true),
            target: target(for: session)
        )
    }

    // MARK: Approval

    /// One approval for `operations` as a whole. Nil when refused.
    static func authorize(
        _ operations: [ClassifiedOperation], on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await ProtectionGate.authorize(
            .classified(operations, target: target(for: session)), policy: policy(for: session), presenter: presenter
        )
    }

    static func authorize(
        _ changes: [DataSourceChangeSet], on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await authorize(changes.flatMap { operations(for: $0, kind: session.kind) }, on: session, presenter: presenter)
    }

    /// One approval for a backup bundle restored document by document,
    /// whose writes are not known when it is approved. The caller calls
    /// `finish()` on it once the restore ends.
    static func authorizeBundle(
        named name: String, on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await ProtectionGate.authorize(
            .sqlStream(name: name, byteCount: nil, target: target(for: session)),
            policy: policy(for: session), presenter: presenter
        )
    }

    // MARK: Writes

    @discardableResult
    static func write(
        _ change: DataSourceChangeSet, on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws -> DataSourceWriteResult {
        try spend(authorization, on: operations(for: change, kind: session.kind), session: session)
        return try await session.connection.write(change)
    }

    static func createCollection(
        _ ref: CollectionRef, options: BerryDocument, on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws {
        try spend(
            authorization, on: createCollectionOperations(ref, options: options, kind: session.kind), session: session
        )
        try await session.connection.createCollection(ref, options: options)
    }

    static func createUser(
        username: String, password: String, roles: [String],
        on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws {
        try spend(authorization, on: createUserOperations(username: username, roles: roles), session: session)
        try await session.connection.createUser(username: username, password: password, roles: roles)
    }

    static func dropUser(
        username: String, on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws {
        try spend(authorization, on: dropUserOperations(username: username), session: session)
        try await session.connection.dropUser(username: username)
    }

    // MARK: Approve, then write

    /// One approval for all of `changes`, then each in order until one
    /// fails.
    static func apply(
        _ changes: [DataSourceChangeSet], on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> DataSourceBatchOutcome {
        guard let authorization = await authorize(changes, on: session, presenter: presenter) else {
            return DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
        }
        defer { authorization.finish() }
        var succeeded = 0
        for change in changes {
            do {
                try await write(change, on: session, authorization: authorization)
                succeeded += 1
            } catch {
                return DataSourceBatchOutcome(succeeded: succeeded, outcome: .failed(error.localizedDescription))
            }
        }
        return DataSourceBatchOutcome(succeeded: succeeded, outcome: .succeeded)
    }

    /// Nil on success; otherwise the error, which for a declined
    /// confirmation is `WriteNotApprovedError`'s description.
    static func applyCreateCollection(
        _ ref: CollectionRef, options: BerryDocument, on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> String? {
        let operations = createCollectionOperations(ref, options: options, kind: session.kind)
        guard let authorization = await authorize(operations, on: session, presenter: presenter) else {
            return WriteNotApprovedError().localizedDescription
        }
        defer { authorization.finish() }
        do {
            try await createCollection(ref, options: options, on: session, authorization: authorization)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func applyCreateUser(
        username: String, password: String, roles: [String],
        on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> String? {
        let operations = createUserOperations(username: username, roles: roles)
        guard let authorization = await authorize(operations, on: session, presenter: presenter) else {
            return WriteNotApprovedError().localizedDescription
        }
        defer { authorization.finish() }
        do {
            try await createUser(
                username: username, password: password, roles: roles, on: session, authorization: authorization
            )
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func applyDropUser(
        username: String, on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> String? {
        guard let authorization = await authorize(
            dropUserOperations(username: username), on: session, presenter: presenter
        ) else {
            return WriteNotApprovedError().localizedDescription
        }
        defer { authorization.finish() }
        do {
            try await dropUser(username: username, on: session, authorization: authorization)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func spend(
        _ authorization: WriteAuthorization, on operations: [ClassifiedOperation], session: DataSourceSession
    ) throws {
        let policy = policy(for: session)
        for operation in operations {
            guard authorization.covers(operation, sessionID: session.id, policy: policy) else {
                throw WriteNotApprovedError()
            }
        }
    }
}

/// The one path to a key-value connection's writes, the counterpart of
/// `DataSourceWriteGate`.
enum KeyValueWriteGate {
    static func policy(for session: KeyValueSession) -> ProtectionPolicy {
        ProtectionPolicy(isProduction: session.isProduction, softDeletionConfirms: QueryService.confirmsDataDeletion)
    }

    /// A typed confirmation that names no single key asks for the
    /// connection's name: the session records only the numbered database it
    /// was opened on, not the one selected since.
    static func target(for session: KeyValueSession) -> WriteTarget {
        WriteTarget(sessionID: session.id, connectionName: session.displayName, databaseName: nil, driver: nil)
    }

    static func operations(for change: KeyValueChangeSet) -> [ClassifiedOperation] {
        KeyValueDangerGuard.classify(change, display: KeyValueCommandPreview.render(change))
    }

    /// One approval for `changes` as a whole. Nil when refused.
    static func authorize(
        _ changes: [KeyValueChangeSet], on session: KeyValueSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await ProtectionGate.authorize(
            .classified(changes.flatMap(operations(for:)), target: target(for: session)),
            policy: policy(for: session), presenter: presenter
        )
    }

    static func write(
        _ change: KeyValueChangeSet, on session: KeyValueSession, authorization: WriteAuthorization
    ) async throws {
        let policy = policy(for: session)
        for operation in operations(for: change) {
            guard authorization.covers(operation, sessionID: session.id, policy: policy) else {
                throw WriteNotApprovedError()
            }
        }
        try await session.connection.write(change)
    }

    /// Approves `change`, then writes it. Nil on success; otherwise the
    /// error, which for a declined confirmation is `WriteNotApprovedError`'s
    /// description.
    static func apply(
        _ change: KeyValueChangeSet, on session: KeyValueSession, presenter: (any WritePrompter)?
    ) async -> String? {
        guard let authorization = await authorize([change], on: session, presenter: presenter) else {
            return WriteNotApprovedError().localizedDescription
        }
        defer { authorization.finish() }
        do {
            try await write(change, on: session, authorization: authorization)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
