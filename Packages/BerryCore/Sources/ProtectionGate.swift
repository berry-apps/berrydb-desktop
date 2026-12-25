import BerryDriverKit
import Foundation

/// How strictly writes on one connection are confirmed. Callers pass a
/// policy to `ProtectionGate` and never branch on its fields themselves, so
/// a stricter environment added later changes no caller.
public struct ProtectionPolicy: Equatable, Sendable {
    public enum Environment: Equatable, Sendable {
        case production
        case unlabelled
    }

    enum WriteGate: Equatable, Sendable {
        /// Ask before statements that lose data, end sessions or drop
        /// accounts.
        case confirmDestructive
        /// Ask before every statement not proven to be a read.
        case confirmEveryWrite
    }

    public let environment: Environment
    /// The user's switch for the soft deletion confirms. It lowers only
    /// those, and only off production.
    public let softDeletionConfirms: Bool

    public init(isProduction: Bool, softDeletionConfirms: Bool) {
        environment = isProduction ? .production : .unlabelled
        self.softDeletionConfirms = softDeletionConfirms
    }

    var writeGate: WriteGate {
        environment == .production ? .confirmEveryWrite : .confirmDestructive
    }

    var isProduction: Bool { environment == .production }
}

/// The connection a write request runs on.
public struct WriteTarget: Equatable, Sendable {
    public let sessionID: UUID
    public let connectionName: String
    public let databaseName: String?
    public let driver: DriverID?

    public init(sessionID: UUID, connectionName: String, databaseName: String?, driver: DriverID?) {
        self.sessionID = sessionID
        self.connectionName = connectionName
        self.databaseName = databaseName
        self.driver = driver
    }

    public init(session: Session) {
        self.init(
            sessionID: session.id, connectionName: session.config.name,
            databaseName: session.requiredDatabase ?? session.config.database, driver: session.config.driver
        )
    }

    /// What a typed confirmation asks for when no single object is named:
    /// the database, or the connection on an engine without database names
    /// such as SQLite. Empty only when both are empty, and the gate refuses
    /// an empty name rather than accept an empty field.
    var confirmationName: String {
        if let databaseName, !databaseName.isEmpty { return databaseName }
        return connectionName
    }
}

/// Applies a protection policy to classified operations. Classifiers say
/// what an operation does; only this type decides whether to ask, whether
/// the answer must be typed, and what must be typed.
public enum ProtectionGate {
    /// What one request asks for. `statements` holds the operations of each
    /// statement text of the request, in order.
    public static func level(
        for statements: [[ClassifiedOperation]], policy: ProtectionPolicy, target: WriteTarget
    ) -> DangerLevel {
        let asking = statements.compactMap { combine(asks(in: $0, policy: policy), target: target) }
        switch asking.count {
        case 0:
            return .safe
        case 1:
            return asking[0].level(target: target)
        default:
            // On production one dialog covers the whole run, so it asks for
            // the database name whatever the statements are: a run of a
            // thousand inserts is approved once, and approving it must
            // cost more than one click.
            if policy.isProduction {
                return .typedConfirm(objectName: target.confirmationName, reason: .batchOnProduction(count: asking.count))
            }
            let typed = asking.filter(\.isTyped)
            if typed.count == 1 { return typed[0].level(target: target) }
            if let first = typed.first {
                return .typedConfirm(objectName: target.confirmationName, reason: first.reason)
            }
            if asking.allSatisfy(\.reason.isSoftDataDeletion) {
                return .confirm(.deleteBatch(count: asking.count))
            }
            return .confirm(mostSevere(asking).reason)
        }
    }

    // MARK: Policy

    struct Ask: Equatable {
        let reason: DangerReason
        let isTyped: Bool
        /// The name to type; nil asks for the database name.
        let typedName: String?

        func level(target: WriteTarget) -> DangerLevel {
            guard isTyped else { return .confirm(reason) }
            if let typedName, !typedName.isEmpty { return .typedConfirm(objectName: typedName, reason: reason) }
            return .typedConfirm(objectName: target.confirmationName, reason: reason)
        }
    }

    static func ask(for operation: ClassifiedOperation, policy: ProtectionPolicy) -> Ask? {
        func confirm(_ reason: DangerReason) -> Ask { Ask(reason: reason, isTyped: false, typedName: nil) }
        func typed(_ reason: DangerReason) -> Ask { Ask(reason: reason, isTyped: true, typedName: operation.typedName) }

        switch policy.writeGate {
        case .confirmEveryWrite:
            switch operation.effect {
            case .read, .statistics, .transactionControl, .sessionState:
                return nil
            case .schemaDrop(.drop):
                return typed(.dropOnProduction)
            case .schemaDrop(.truncate):
                return typed(.truncateOnProduction)
            case .dataLossDDL:
                return typed(.dropColumn)
            case .sessionControl:
                return typed(.terminateSession)
            case .accountDrop:
                return typed(.dropAccount)
            case .dataWrite(.update, hasTopLevelWhere: false):
                return confirm(.updateWithoutWhere)
            case .dataWrite(.delete, hasTopLevelWhere: false):
                return confirm(.deleteWithoutWhere)
            case .unknown:
                return confirm(.unrecognizedOnProduction)
            case .lockingRead, .dataWrite, .schemaChange, .privilege, .serverSideEffect, .procedural:
                return confirm(.writeOnProduction)
            }
        case .confirmDestructive:
            let ask: Ask
            switch operation.effect {
            case .dataWrite(.update, hasTopLevelWhere: false):
                ask = confirm(.updateWithoutWhere)
            case .dataWrite(.delete, hasTopLevelWhere: false):
                ask = confirm(.deleteWithoutWhere)
            case .dataWrite(.delete, hasTopLevelWhere: true):
                ask = confirm(.deleteData)
            case .schemaDrop(.drop):
                ask = confirm(.dropObject)
            case .schemaDrop(.truncate):
                ask = confirm(.truncateTable)
            case .dataLossDDL:
                ask = confirm(.dropColumn)
            case .sessionControl:
                ask = confirm(.terminateSession)
            case .accountDrop:
                // Typed on every connection, like dropping a MongoDB user,
                // and not lowered by the soft deletion switch.
                return typed(.dropAccount)
            default:
                return nil
            }
            if ask.reason.isSoftDataDeletion, !policy.softDeletionConfirms { return nil }
            return ask
        }
    }

    static func asks(in operations: [ClassifiedOperation], policy: ProtectionPolicy) -> [Ask] {
        operations.compactMap { ask(for: $0, policy: policy) }
    }

    /// One statement text's asks as one: typed when any is, naming the
    /// object only when exactly one typed operation names one.
    static func combine(_ asks: [Ask], target: WriteTarget) -> Ask? {
        guard !asks.isEmpty else { return nil }
        let typed = asks.filter(\.isTyped)
        if typed.count == 1 { return typed[0] }
        if let first = typed.first { return Ask(reason: first.reason, isTyped: true, typedName: nil) }
        return mostSevere(asks)
    }

    private static func mostSevere(_ asks: [Ask]) -> Ask {
        asks.max { severity($0.reason) < severity($1.reason) } ?? asks[0]
    }

    /// Orders confirm reasons so the sharpest warning is the one shown.
    /// Ties keep the first statement's reason.
    private static func severity(_ reason: DangerReason) -> Int {
        switch reason {
        case .updateWithoutWhere, .deleteWithoutWhere: 6
        case .terminateSession: 5
        case .unrecognizedOnProduction: 4
        case .writeOnProduction: 3
        case .dropObject, .truncateTable, .dropColumn: 2
        default: 1
        }
    }
}

// MARK: - Requests, prompts and authorizations

/// A write to approve before it runs.
public enum WriteRequest: Sendable {
    /// Statements known up front, such as an editor run or a designer's DDL.
    case sqlStatements([String], target: WriteTarget)
    /// The statements that create an account and make its grants.
    /// `highPrivileges` names the grants that give control over the server,
    /// which the dialect knows and the statement text does not say.
    case accountCreation([String], highPrivileges: [String], target: WriteTarget)
    /// A script read and run statement by statement, such as an import or a
    /// restore, whose statements are not known when it is approved.
    /// `estimate` is what reading ahead in the file found, for the dialog. A
    /// `rowImport` estimate marks the inserts the app writes for a data file.
    case sqlStream(name: String, byteCount: Int64?, estimate: WriteEstimate? = nil, target: WriteTarget)
    /// A file handed to a client tool such as psql, mysql, sqlite3 or
    /// pg_restore, which sends its statements itself.
    case externalTool(ExternalToolRun, target: WriteTarget)
    /// Operations a non-SQL classifier produced.
    case classified([ClassifiedOperation], target: WriteTarget)
}

/// One dialog for a whole request.
public struct WritePrompt: Sendable {
    /// What to ask; never `.safe`.
    public let level: DangerLevel
    /// Every operation of the request, so the dialog can list them and
    /// count them by effect. Empty for a script.
    public let operations: [ClassifiedOperation]
    /// The server session the request acts on, for a request that does.
    public internal(set) var session: SessionSnapshot?
    public internal(set) var sessionAction: SessionAction?
    /// The script's file name and size, for a script request.
    public let scriptName: String?
    public let byteCount: Int64?
    public let target: WriteTarget
    public let isProduction: Bool
    /// The tool and its flags, when a client tool runs the file.
    public internal(set) var externalTool: ExternalToolRun?
    /// What reading ahead in the file found; nil when nothing was counted.
    public internal(set) var estimate: WriteEstimate?

    /// The text a typed confirmation must match, when the level needs one.
    public var expectedTypedName: String? {
        if case .typedConfirm(let name, _) = level { return name }
        return nil
    }
}

/// A prompter's answer. The gate compares the typed text with the name it
/// asked for, so a prompter cannot approve a typed confirmation by itself.
public enum WritePromptAnswer: Equatable, Sendable {
    case approved(typed: String?)
    case declined
}

/// Shows a write prompt and reports the answer. It decides nothing: the
/// level, and whether a typed answer matches, come from `ProtectionGate`.
public protocol WritePrompter: Sendable {
    func present(_ prompt: WritePrompt) async -> WritePromptAnswer
}

/// Proof that a write was approved, for the session it was approved on.
/// Only `ProtectionGate` creates one: the initializer is internal to this
/// module rather than `package`, because every target of the package could
/// otherwise mint an approval.
public struct WriteAuthorization: Sendable {
    let sessionID: UUID
    let policy: ProtectionPolicy
    let allowance: Allowance
    /// The client tool run this approves; nil for statements and scripts.
    let externalTool: ExternalToolRun?

    init(sessionID: UUID, policy: ProtectionPolicy, allowance: Allowance, externalTool: ExternalToolRun? = nil) {
        self.sessionID = sessionID
        self.policy = policy
        self.allowance = allowance
        self.externalTool = externalTool
    }

    /// Ends the authorization: statements it did not cover yet, and every
    /// statement of a script, need their own approval from now on.
    public func finish() {
        allowance.finish()
    }

    /// Whether `sql`, about to run on `sessionID` and needing `level`
    /// under `currentPolicy`, was approved. An approved statement covers as
    /// many runs as it appeared in the request; each use is consumed. A
    /// script approved off production covers only the soft deletion
    /// confirms, as a run of the file did before, so an UPDATE without WHERE
    /// inside it still asks.
    func covers(_ sql: String, sessionID: UUID, policy currentPolicy: ProtectionPolicy, level: DangerLevel) -> Bool {
        guard sessionID == self.sessionID, currentPolicy.environment == policy.environment else { return false }
        if allowance.isForOwnStatements { return allowance.consume(sql) }
        if allowance.isStream, !policy.isProduction {
            guard case .confirm(let reason) = level, reason.isSoftDataDeletion else { return false }
        }
        return allowance.consume(sql)
    }

    /// Whether this is the approval of the client tool run `run` on
    /// `sessionID`, not yet finished. An approval of a tool run covers no
    /// statement, and an approval of statements or of a script starts no
    /// tool.
    func permits(_ run: ExternalToolRun, sessionID: UUID) -> Bool {
        sessionID == self.sessionID && externalTool == run && !allowance.isFinished
    }

    /// The statements of a request, each usable as many times as it was
    /// approved, or every statement of a script until it finishes.
    final class Allowance: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: [String: Int]
        private var finished = false
        let isStream: Bool
        /// The app writes every statement of the stream itself, and the
        /// question said what they do together.
        let isForOwnStatements: Bool

        init(statements: [String]) {
            remaining = statements.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            isStream = false
            isForOwnStatements = false
        }

        init(stream: Void, isForOwnStatements: Bool = false) {
            remaining = [:]
            isStream = true
            self.isForOwnStatements = isForOwnStatements
        }

        func consume(_ sql: String) -> Bool {
            lock.withLock {
                guard !finished else { return false }
                if isStream { return true }
                guard let count = remaining[sql], count > 0 else { return false }
                remaining[sql] = count - 1
                return true
            }
        }

        func finish() {
            lock.withLock { finished = true }
        }

        var isFinished: Bool {
            lock.withLock { finished }
        }
    }
}

extension ProtectionGate {
    /// Classifies the request, applies `policy`, and asks `presenter` once
    /// when the request needs it. Nil means refused: declined, typed wrong,
    /// a typed confirmation with no name to ask for, or no presenter on
    /// production. Off production a request with no presenter runs, as
    /// before, so tests and work in the background are unchanged.
    public static func authorize(
        _ request: WriteRequest, policy: ProtectionPolicy, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        let target: WriteTarget
        let level: DangerLevel
        let operations: [ClassifiedOperation]
        let allowance: WriteAuthorization.Allowance
        var scriptName: String?
        var byteCount: Int64?
        var externalTool: ExternalToolRun?
        var estimate: WriteEstimate?
        switch request {
        case .sqlStatements(let statements, let requestTarget):
            target = requestTarget
            let classified = statements.map { DangerGuard.classify($0, driver: requestTarget.driver) }
            level = self.level(for: classified, policy: policy, target: requestTarget)
            operations = classified.flatMap { $0 }
            allowance = .init(statements: statements)
        case .accountCreation(let statements, let highPrivileges, let requestTarget):
            target = requestTarget
            let classified = statements.map { DangerGuard.classify($0, driver: requestTarget.driver) }
            // Named in place of the count a batch gives, which hides what is
            // granted. Off production the designer's own warning is enough.
            level = policy.isProduction && !highPrivileges.isEmpty
                ? .typedConfirm(objectName: requestTarget.confirmationName, reason: .highPrivilegeGrant(highPrivileges))
                : self.level(for: classified, policy: policy, target: requestTarget)
            operations = classified.flatMap { $0 }
            allowance = .init(statements: statements)
        case .sqlStream(let name, let size, let found, let requestTarget):
            target = requestTarget
            // Approved as a whole on production. Off production nothing is
            // asked up front; its statements meet the per-statement rules as
            // they run.
            level = policy.isProduction
                ? productionLevel(forStreamNamed: name, estimate: found, target: requestTarget)
                : .safe
            operations = []
            allowance = .init(stream: ())
            scriptName = name
            byteCount = size
            estimate = found
        case .externalTool(let run, let requestTarget):
            target = requestTarget
            level = self.level(for: run, policy: policy, target: requestTarget)
            operations = []
            // No statement is covered: the tool sends its own, and the
            // approval is checked where the tool is started.
            allowance = .init(statements: [])
            scriptName = run.fileName
            byteCount = run.byteCount
            externalTool = run
            estimate = run.estimate
        case .classified(let classified, let requestTarget):
            target = requestTarget
            level = self.level(for: classified.map { [$0] }, policy: policy, target: requestTarget)
            operations = classified
            allowance = .init(statements: classified.map(\.display))
        }
        var prompt = WritePrompt(
            level: level, operations: operations, scriptName: scriptName, byteCount: byteCount,
            target: target, isProduction: policy.isProduction
        )
        prompt.externalTool = externalTool
        prompt.estimate = estimate
        guard await approves(prompt, policy: policy, presenter: presenter) else { return nil }
        return WriteAuthorization(
            sessionID: target.sessionID, policy: policy, allowance: allowance, externalTool: externalTool
        )
    }

    /// A script is approved by typing the database name. Rows going into a
    /// table known to be empty overwrite and mix with nothing, and emptying
    /// it again undoes them, so there a click is enough.
    private static func productionLevel(
        forStreamNamed name: String, estimate: WriteEstimate?, target: WriteTarget
    ) -> DangerLevel {
        guard case .rowImport(let rows)? = estimate else {
            return .typedConfirm(objectName: target.confirmationName, reason: .scriptOnProduction(name: name))
        }
        let reason = DangerReason.importOnProduction(table: rows.table)
        return rows.tableContents == .empty
            ? .confirm(reason) : .typedConfirm(objectName: target.confirmationName, reason: reason)
    }

    static func approves(_ prompt: WritePrompt, policy: ProtectionPolicy, presenter: (any WritePrompter)?) async -> Bool {
        if prompt.level == .safe { return true }
        if let name = prompt.expectedTypedName, name.isEmpty { return false }
        guard let presenter else { return !policy.isProduction }
        switch await presenter.present(prompt) {
        case .declined:
            return false
        case .approved(let typed):
            guard let expected = prompt.expectedTypedName else { return true }
            return typed == expected
        }
    }
}

extension ProtectionGate {
    /// Approval of a data file's import that does more than add rows. Built
    /// apart from a script's, which off production leaves each statement to
    /// be asked about on its own: here the app writes them, and one question
    /// names what they do. Replacing the rows of a table is asked about on
    /// every connection, whatever the switch for soft deletions says.
    static func authorize(
        _ rows: RowImportEstimate, from file: CSVImporter.SourceFile?, policy: ProtectionPolicy, target: WriteTarget,
        presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        let name = file?.name ?? rows.table, estimate = WriteEstimate.rowImport(rows)
        let level: DangerLevel = if policy.isProduction {
            productionLevel(forStreamNamed: name, estimate: estimate, target: target)
        } else {
            estimate.isDestructive ? .confirm(.replaceRows(table: rows.table)) : .safe
        }
        var prompt = WritePrompt(
            level: level, operations: [], scriptName: name, byteCount: file?.byteCount, target: target,
            isProduction: policy.isProduction
        )
        prompt.estimate = estimate
        guard await approves(prompt, policy: policy, presenter: presenter) else { return nil }
        return WriteAuthorization(
            sessionID: target.sessionID, policy: policy, allowance: .init(stream: (), isForOwnStatements: true)
        )
    }

    /// Approval to act on `session` by running `sql` once. Built apart from
    /// the classifier: the request says what it does, so it asks whatever
    /// the engine's statement looks like, and it names the session's own
    /// identifier as the text to type on production. Without a presenter it
    /// is refused on every connection, since ending a session is never work
    /// the app does unasked.
    static func authorize(
        _ action: SessionAction, on session: SessionSnapshot, sql: String, policy: ProtectionPolicy,
        target: WriteTarget, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        let approved = WriteAuthorization(sessionID: target.sessionID, policy: policy, allowance: .init(statements: [sql]))
        let operation = ClassifiedOperation(effect: .sessionControl, display: sql, typedName: session.key.id.text)
        guard let presenter, let ask = ask(for: operation, policy: policy) else { return nil }
        var prompt = WritePrompt(
            level: ask.level(target: target), operations: [operation], scriptName: nil, byteCount: nil,
            target: target, isProduction: policy.isProduction
        )
        prompt.session = session
        prompt.sessionAction = action
        return await approves(prompt, policy: policy, presenter: presenter) ? approved : nil
    }
}
