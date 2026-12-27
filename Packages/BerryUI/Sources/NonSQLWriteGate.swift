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
/// `createUser`, `dropUser` or `changePassword` on its own.
enum DataSourceWriteGate {
    static func policy(for session: DataSourceSession) -> ProtectionPolicy {
        ProtectionPolicy(session.protection, softDeletionConfirms: QueryService.confirmsDataDeletion)
    }

    /// Without a database, as on Qdrant, a typed confirmation that names no
    /// single object asks for the connection's name.
    ///
    /// - Parameter isAccount: the write is to an account. MongoDB can keep the
    ///   accounts in another database than the one the connection works in,
    ///   and the write then goes there.
    static func target(for session: DataSourceSession, isAccount: Bool = false) -> WriteTarget {
        let accounts = isAccount ? session.connection.accountScope?.accounts : nil
        return WriteTarget(
            sessionID: session.id, connectionName: session.displayName,
            databaseName: accounts ?? session.workingDatabase, driver: nil
        )
    }

    // MARK: Classification

    static func operations(for change: DataSourceChangeSet, kind: DataSourceKind) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classify(change, display: DataSourceCommandPreview.render(change, kind: kind))
    }

    /// The writes `query` carries; empty for a read, which needs no
    /// approval.
    static func operations(for query: DataSourceQuery) -> [ClassifiedOperation] {
        guard case .mongoAggregate(let collection, let pipeline) = query else { return [] }
        return DataSourceDangerGuard.classify(
            query, display: DataSourceCommandPreview.renderAggregate(collection: collection, pipeline: pipeline)
        )
    }

    /// The same on `session`, where read-only mode also takes in what is not
    /// known to only read.
    static func operations(for query: DataSourceQuery, on session: DataSourceSession) -> [ClassifiedOperation] {
        let writes = operations(for: query)
        guard writes.isEmpty, session.protection.isReadOnly, DataSourceDangerGuard.hasUnprovenStage(query) else { return writes }
        return [ClassifiedOperation(effect: .unknown, display: "")]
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
    static func createUserOperations(
        username: String, roles: [String], on session: DataSourceSession
    ) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classifyCreateUser(
            display: DataSourceUserCommandPreview.render(
                username: username, roles: roles, scope: session.connection.accountScope
            )
        )
    }

    static func dropUserOperations(username: String, on session: DataSourceSession) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classifyDropUser(
            username: username,
            display: DataSourceUserCommandPreview.renderDrop(username: username, scope: session.connection.accountScope)
        )
    }

    /// The password is left out, as in `createUserOperations`.
    static func passwordChangeOperations(username: String, on session: DataSourceSession) -> [ClassifiedOperation] {
        DataSourceDangerGuard.classifyPasswordChange(
            display: DataSourceUserCommandPreview.renderPasswordChange(
                username: username, scope: session.connection.accountScope
            )
        )
    }

    /// What one request for `changes` asks for, for a surface that shows
    /// the request before the gate is asked, such as the assistant's
    /// approval card. Neither the soft deletion switch nor a connection that
    /// never asks is applied, so the card still names the risk.
    static func level(for changes: [DataSourceChangeSet], on session: DataSourceSession) -> DangerLevel {
        level(for: changes.flatMap { operations(for: $0, kind: session.kind) }, on: session)
    }

    /// The same for classified operations, each asked about on its own, as
    /// `authorize` asks about them.
    static func level(for operations: [ClassifiedOperation], on session: DataSourceSession) -> DangerLevel {
        ProtectionGate.level(
            for: operations.map { [$0] },
            policy: .namingRisks(of: session.protection),
            target: target(for: session)
        )
    }

    /// What `authorize` asks before `change`, for a sheet that puts the
    /// question itself and answers with `ReviewAnswer`.
    static func question(for change: DataSourceChangeSet, on session: DataSourceSession) -> DangerLevel {
        ProtectionGate.level(
            for: operations(for: change, kind: session.kind).map { [$0] }, policy: policy(for: session), target: target(for: session)
        )
    }

    // MARK: Approval

    /// One approval for `operations` as a whole. Nil when refused.
    /// `isAccount` as in `target`.
    static func authorize(
        _ operations: [ClassifiedOperation], isAccount: Bool = false, on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await ProtectionGate.authorize(
            .classified(operations, target: target(for: session, isAccount: isAccount)),
            policy: policy(for: session), presenter: presenter
        )
    }

    static func authorize(
        _ changes: [DataSourceChangeSet], on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await authorize(changes.flatMap { operations(for: $0, kind: session.kind) }, on: session, presenter: presenter)
    }

    /// The approvals of one restore. `drops` is there when what the bundle
    /// replaces was asked about by itself.
    struct BundleAuthorization {
        fileprivate let bundle: WriteAuthorization
        fileprivate let drops: WriteAuthorization?

        func finish() {
            bundle.finish()
            drops?.finish()
        }
    }

    /// One approval for a backup bundle restored document by document,
    /// whose writes are not known when it is approved, and which drops the
    /// collections `replaced`. The caller calls `finish()` on it once
    /// the restore ends.
    static func authorizeBundle(
        named name: String, documents: Int?, replacing replaced: [String], dropsFirst: Bool = false,
        on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> BundleAuthorization? {
        let estimate = WriteEstimate.bundle(documents: documents, replacing: replaced, dropsFirst: dropsFirst)
        let request = WriteRequest.sqlStream(name: name, byteCount: nil, estimate: estimate, target: target(for: session))
        let policy = Self.policy(for: session)
        guard let bundle = await ProtectionGate.authorize(request, policy: policy, presenter: presenter) else { return nil }
        // Where nothing is asked before a script, nothing was asked for the
        // bundle, though its approval covers a drop, so the drops are asked
        // about by themselves.
        if policy.asksBeforeScripts || replaced.isEmpty { return BundleAuthorization(bundle: bundle, drops: nil) }
        let changes = replaced.map { DataSourceChangeSet.dropCollection(collection: $0) }
        guard let drops = await authorize(changes, on: session, presenter: presenter) else {
            bundle.finish()
            return nil
        }
        return BundleAuthorization(bundle: bundle, drops: drops)
    }

    // MARK: Writes

    @discardableResult
    static func write(
        _ change: DataSourceChangeSet, on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws -> DataSourceWriteResult {
        try spend(authorization, on: operations(for: change, kind: session.kind), session: session)
        return try await session.live.sending(isWrite: true) { try await $0.write(change) }
    }

    /// Inserts one document of a bundle that `authorizeBundle` approved as a
    /// whole. Such an approval is matched on what the operation does, not
    /// on its text, so the command is not rendered for each document of a
    /// restore; an approval of any other kind does not cover the insert.
    static func insertBundleDocument(
        _ document: BerryDocument, into collection: String,
        on session: DataSourceSession, authorization: BundleAuthorization
    ) async throws {
        let change = DataSourceChangeSet.insert(collection: collection, document: document)
        try spend(authorization.bundle, on: DataSourceDangerGuard.classify(change, display: ""), session: session)
        _ = try await session.live.sending(isWrite: true) { try await $0.write(change) }
    }

    /// Drops a collection that the bundle replaces, or an unfinished one that
    /// the restore made.
    static func dropForBundle(
        _ collection: String, isReplaced: Bool, on session: DataSourceSession, authorization: BundleAuthorization
    ) async throws {
        let approval = isReplaced ? authorization.drops ?? authorization.bundle : authorization.bundle
        try await write(.dropCollection(collection: collection), on: session, authorization: approval)
    }

    /// Drops a collection that the bundle replaces and gives its name to
    /// `other`.
    static func replaceForBundle(
        _ collection: String, with other: String, on session: DataSourceSession, authorization: BundleAuthorization
    ) async throws {
        let drop = operations(for: .dropCollection(collection: collection), kind: session.kind)
        try spend(authorization.drops ?? authorization.bundle, on: drop, session: session)
        try await session.live.sending(isWrite: true) { try await $0.replace(collection, with: other) }
    }

    /// Creates a collection of a bundle, or adds to it what waits for the
    /// documents. Matched like `insertBundleDocument`.
    static func changeForBundle(
        on session: DataSourceSession, authorization: BundleAuthorization,
        _ change: (any DataSourceConnection) async throws -> [RefusedSetting]
    ) async throws -> [RefusedSetting] {
        try spend(authorization.bundle, on: DataSourceDangerGuard.classifyCreateCollection(display: ""), session: session)
        return try await session.live.sending(isWrite: true) { try await change($0) }
    }

    /// The result stream of `query`. A read is returned as it is. A query
    /// that writes, an aggregation with a `$out` or `$merge` stage, is
    /// approved first like any other write; nil when that is refused, or when
    /// the task was cancelled meanwhile.
    static func stream(
        _ query: DataSourceQuery, on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> AsyncThrowingStream<DataSourceEvent, Error>? {
        let operations = operations(for: query, on: session)
        guard !operations.isEmpty else { return session.query(query) }
        guard let authorization = await authorize(operations, on: session, presenter: presenter) else { return nil }
        defer { authorization.finish() }
        guard !Task.isCancelled, (try? spend(authorization, on: operations, session: session)) != nil else { return nil }
        return session.query(query, isWrite: true)
    }

    /// The same for a query whose answer has columns, ES|QL. What is not known
    /// to only read is approved first.
    static func rows(
        of query: String, on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> AsyncThrowingStream<ResultEvent, Error>? {
        guard session.connection is any RowQueryConnection else { return nil }
        let operation = ESQL.classify(query)
        if operation.effect != .read {
            guard let authorization = await authorize([operation], on: session, presenter: presenter) else { return nil }
            defer { authorization.finish() }
            guard (try? spend(authorization, on: [operation], session: session)) != nil else { return nil }
        }
        guard !Task.isCancelled else { return nil }
        return session.live.events(isWrite: operation.effect != .read) { connection -> AsyncThrowingStream<ResultEvent, Error> in
            guard let connection = connection as? any RowQueryConnection else {
                return AsyncThrowingStream { $0.finish(throwing: DriverError.notConnected) }
            }
            return connection.rows(of: query)
        }
    }

    static func createCollection(
        _ ref: CollectionRef, options: BerryDocument, on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws {
        try spend(
            authorization, on: createCollectionOperations(ref, options: options, kind: session.kind), session: session
        )
        try await session.live.sending(isWrite: true) {
            try await $0.createCollection(ref, options: options)
        }
    }

    static func createUser(
        username: String, password: String, roles: [String],
        on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws {
        try spend(authorization, on: createUserOperations(username: username, roles: roles, on: session), session: session)
        try await session.live.sending(isWrite: true) {
            try await $0.createUser(username: username, password: password, roles: roles)
        }
    }

    static func dropUser(
        username: String, on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws {
        try spend(authorization, on: dropUserOperations(username: username, on: session), session: session)
        try await session.live.sending(isWrite: true) { try await $0.dropUser(username: username) }
    }

    static func changePassword(
        of username: String, to password: String, on session: DataSourceSession, authorization: WriteAuthorization
    ) async throws {
        try spend(authorization, on: passwordChangeOperations(username: username, on: session), session: session)
        try await session.live.sending(isWrite: true) {
            try await $0.changePassword(of: username, to: password)
        }
    }

    // MARK: Approve, then write

    /// One approval for all of `changes`, then each in order until one
    /// fails or the task is cancelled, which is asked before each. A write
    /// that was sent runs in a task of its own: cancelling its request would
    /// leave open whether the server carried it out. None runs and nothing is
    /// asked when one of them deletes a document without an id.
    static func apply(
        _ changes: [DataSourceChangeSet], on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> DataSourceBatchOutcome {
        do {
            try changes.forEach(DataSourceDangerGuard.requireDocumentID)
        } catch {
            return DataSourceBatchOutcome(succeeded: 0, outcome: .failed(error.localizedDescription))
        }
        guard let authorization = await authorize(changes, on: session, presenter: presenter) else {
            return DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled)
        }
        defer { authorization.finish() }
        var succeeded = 0
        var affected = 0
        for change in changes {
            if Task.isCancelled {
                return DataSourceBatchOutcome(succeeded: succeeded, affected: affected, outcome: .cancelled)
            }
            do {
                let written = try await Task {
                    try await write(change, on: session, authorization: authorization).affectedCount
                }.value
                affected = affected.addingWithinRange(written)
                succeeded += 1
            } catch {
                var batch = DataSourceBatchOutcome(
                    succeeded: succeeded, affected: affected, outcome: .failed(error.localizedDescription),
                    isConnectionLost: DataSourceError.isConnectionLost(error)
                )
                batch.isUnanswered = (error as? DriverError)?.isWriteOutcomeUnknown == true
                return batch
            }
        }
        return DataSourceBatchOutcome(succeeded: succeeded, affected: affected, outcome: .succeeded)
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
        let operations = createUserOperations(username: username, roles: roles, on: session)
        guard let authorization = await authorize(operations, isAccount: true, on: session, presenter: presenter) else {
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
            dropUserOperations(username: username, on: session), isAccount: true, on: session, presenter: presenter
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

    static func applyPasswordChange(
        of username: String, to password: String, on session: DataSourceSession, presenter: (any WritePrompter)?
    ) async -> PasswordChangeOutcome {
        let operations = passwordChangeOperations(username: username, on: session)
        let approval = await authorize(operations, isAccount: true, on: session, presenter: presenter)
        guard let authorization = approval else { return .declined }
        defer { authorization.finish() }
        do {
            try await changePassword(of: username, to: password, on: session, authorization: authorization)
            return .changed
        } catch {
            let text = error.localizedDescription.replacingOccurrences(
                of: password, with: DataSourceUserCommandPreview.maskedPassword
            )
            // A command that was cancelled had been sent.
            let isStopped = if case DataSourceError.cancelled = error { true } else { error is CancellationError }
            let isUnanswered = isStopped || error.isLostConnection || DataSourceError.isConnectionLost(error)
            return isUnanswered ? .unknown(text) : .refused(text)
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
        ProtectionPolicy(session.protection, softDeletionConfirms: QueryService.confirmsDataDeletion)
    }

    /// A typed confirmation that names no single key asks for the
    /// connection's name: the session records only the numbered database it
    /// was opened on, not the one selected since.
    static func target(for session: KeyValueSession) -> WriteTarget {
        WriteTarget(sessionID: session.id, connectionName: session.displayName, databaseName: nil, driver: nil)
    }

    /// The question names the database as the one of the console does, and an
    /// approval holds only there: the same key can be another one elsewhere.
    ///
    /// - Parameter database: nil for a store without numbered databases.
    static func operations(for change: KeyValueChangeSet, in database: Int?) -> [ClassifiedOperation] {
        let command = KeyValueCommandPreview.render(change)
        let place = database.map { KeyConsoleState(database: $0).prompt + " " } ?? ""
        return KeyValueDangerGuard.classify(change, display: place + command)
    }

    /// One approval for `changes` as a whole. Nil when refused.
    static func authorize(
        _ changes: [KeyValueChangeSet], in database: Int? = nil, on session: KeyValueSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        await ProtectionGate.authorize(
            .classified(changes.flatMap { operations(for: $0, in: database) }, target: target(for: session)),
            policy: policy(for: session), presenter: presenter
        )
    }

    static func write(
        _ change: KeyValueChangeSet, in database: Int? = nil, on session: KeyValueSession, authorization: WriteAuthorization
    ) async throws {
        try spend(authorization, on: operations(for: change, in: database), session: session, under: policy(for: session))
        do {
            try await session.live.sending(isWrite: true) { try await $0.write(change) }
        } catch let reason as KeyValueConnectionError {
            throw OutcomeUnknownError(reason: reason)
        }
    }

    /// One approval for commands that somebody typed, as a whole. Each is
    /// classified as a read, a write or more; an unknown one is no read. The
    /// question names the database of each.
    static func authorize(
        _ steps: [KeyCommandStep], on session: KeyValueSession, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        let current = policy(for: session)
        let operations = steps.map { $0.classified(isReadOnly: current.protection.isReadOnly) }
        return await ProtectionGate.authorize(
            .classified(operations, target: target(for: session)), policy: current, presenter: presenter
        )
    }

    /// The only way a typed command reaches the server.
    static func send(
        _ step: KeyCommandStep, through channel: any KeyValueChannel, of session: KeyValueSession,
        authorization: WriteAuthorization
    ) async throws -> KeyValueReply {
        let current = policy(for: session)
        let operation = step.classified(isReadOnly: current.protection.isReadOnly)
        try spend(authorization, on: [operation], session: session, under: current)
        return try await channel.send(step.command.arguments, waits: step.command.info?.waits ?? false)
    }

    private static func spend(
        _ authorization: WriteAuthorization, on operations: [ClassifiedOperation], session: KeyValueSession,
        under policy: ProtectionPolicy
    ) throws {
        for operation in operations {
            guard authorization.covers(operation, sessionID: session.id, policy: policy) else {
                throw WriteNotApprovedError()
            }
        }
    }

    /// Approves `change`, then writes it.
    ///
    /// `isStillShown` says whether the database that `change` was made for is
    /// still the chosen one once the approval is there.
    static func run(
        _ change: KeyValueChangeSet, in database: Int?, on session: KeyValueSession, presenter: (any WritePrompter)?,
        isStillShown: @MainActor () -> Bool = { true }
    ) async throws {
        guard let authorization = await authorize([change], in: database, on: session, presenter: presenter) else {
            throw WriteNotApprovedError()
        }
        defer { authorization.finish() }
        guard await isStillShown() else { throw DatabaseChangedError() }
        try await write(change, in: database, on: session, authorization: authorization)
    }

    /// `run` with nil on success; otherwise the error, which for a declined
    /// confirmation is `WriteNotApprovedError`'s description.
    static func apply(
        _ change: KeyValueChangeSet, in database: Int? = nil, on session: KeyValueSession, presenter: (any WritePrompter)?,
        isStillShown: @MainActor () -> Bool = { true }
    ) async -> String? {
        do {
            try await run(change, in: database, on: session, presenter: presenter, isStillShown: isStillShown)
            return nil
        } catch {
            return message(for: error)
        }
    }

    static func message(for error: any Error) -> String {
        switch error {
        case KeyValueWriteError.keyExists(let key):
            L("A key named “\(key.display)” already exists. Choose another name.")
        case KeyValueWriteError.memberExists(let name):
            L("“\(name.display)” is already there, so nothing was changed. Edit it in the list, or load more to find it.")
        case KeyValueWriteError.keyMissing:
            L("The key is gone: it expired or was deleted. Nothing was changed.")
        case KeyValueWriteError.listChanged:
            L("The list had changed, so nothing was removed. This is how it is now.")
        case KeyValueWriteError.valueChanged(now: nil):
            L("The value was removed on the server after it was read, so nothing was written.")
        case KeyValueWriteError.valueChanged:
            L("The value was changed on the server after it was read, so nothing was written.")
        case KeyValueConnectionError.lost:
            L("Connection lost")
        case KeyValueConnectionError.noAnswer:
            L("The server did not answer in time.")
        default:
            error.localizedDescription
        }
    }

    /// The connection ended before the answer to a write came, and the server
    /// can have carried it out.
    struct OutcomeUnknownError: LocalizedError {
        let reason: KeyValueConnectionError
        var errorDescription: String? {
            KeyValueWriteGate.sentence(KeyValueWriteGate.message(for: reason)) + " " + L("Whether the change was made is not known.")
        }
    }

    /// `text` as one of several sentences.
    static func sentence(_ text: String) -> String { text.hasSuffix(".") ? text : text + "." }

    struct DatabaseChangedError: LocalizedError {
        var errorDescription: String? { L("Another database was chosen meanwhile, so nothing was changed.") }
    }
}
