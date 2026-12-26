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

    public let protection: ConnectionProtection
    /// The user's switch for the soft deletion confirms. It lowers only
    /// those, and only where no level was chosen for the connection.
    public let softDeletionConfirms: Bool

    public init(isProduction: Bool, softDeletionConfirms: Bool) {
        self.init(ConnectionProtection(isProduction: isProduction), softDeletionConfirms: softDeletionConfirms)
    }

    public init(_ protection: ConnectionProtection, softDeletionConfirms: Bool) {
        self.protection = protection
        self.softDeletionConfirms = softDeletionConfirms || protection.chosenConfirmation != nil
    }

    /// The policy of a card that names the risk of a statement which somebody
    /// has to approve whatever the connection asks.
    public static func namingRisks(of protection: ConnectionProtection) -> ProtectionPolicy {
        var protection = protection
        if protection.chosenConfirmation == .never { protection.chosenConfirmation = nil }
        return ProtectionPolicy(protection, softDeletionConfirms: true)
    }

    public var environment: Environment { protection.isProduction ? .production : .unlabelled }

    var isProduction: Bool { environment == .production }

    /// A script is asked about once, as a whole, before it starts. Where no
    /// level was chosen it is not, and its statements meet the rules one by
    /// one, without the soft deletion confirms.
    package var asksBeforeScripts: Bool {
        protection.confirmation == .everyWrite || protection.chosenConfirmation == .destructive
    }

    private var asksBeforeSoftDeletions: Bool {
        switch protection.confirmation {
        case .never: false
        case .destructive: softDeletionConfirms
        case .everyWrite: true
        }
    }

    /// Whether what was approved under `earlier` is still enough: nothing
    /// asks for more now. The default level and `destructive` are the same
    /// `confirmation` and differ in the other two.
    func isMet(by earlier: ProtectionPolicy) -> Bool {
        environment == earlier.environment && protection.confirmation <= earlier.protection.confirmation
            && (earlier.asksBeforeSoftDeletions || !asksBeforeSoftDeletions)
            && (earlier.asksBeforeScripts || !asksBeforeScripts)
            && (earlier.protection.asksForOwner || !protection.asksForOwner)
    }
}

/// The connection a write request runs on.
public struct WriteTarget: Equatable, Sendable {
    public let sessionID: UUID
    public let connectionName: String
    public let databaseName: String?
    /// The statements run in a database that cannot be named, or in more than
    /// one, which the question then says in place of a name.
    public let isDatabaseUnknown: Bool
    public let driver: DriverID?

    public init(sessionID: UUID, connectionName: String, databaseName: String?, driver: DriverID?) {
        self.sessionID = sessionID
        self.connectionName = connectionName
        self.databaseName = databaseName
        isDatabaseUnknown = false
        self.driver = driver
    }

    /// Names the database that the writes among `statements` run in: not the
    /// one the connection was opened on, once a `USE` has moved it or one of
    /// `statements` does.
    public init(session: Session, running statements: [String] = []) {
        self.init(session: session, database: .ofWrites(in: statements, on: session))
    }

    /// For a script, of which `estimate` is what was read ahead. It can go on
    /// after a `USE` that failed, so what stands after one has no certain
    /// database. `start` is the one it is started in, nil for that of the
    /// connection.
    init(session: Session, script estimate: ScriptEstimate?, startingIn start: StatementDatabase? = nil) {
        let database: StatementDatabase = estimate?.changesDatabase == true ? .unknown : start ?? .next(on: session)
        self.init(session: session, database: database)
    }

    private init(session: Session, database: StatementDatabase) {
        sessionID = session.id
        connectionName = session.config.name
        databaseName = database.name
        isDatabaseUnknown = database == .unknown
        driver = session.config.driver
    }

    /// What a typed confirmation asks for when no single object is named:
    /// the database, or the connection where the database is not known and on
    /// an engine without database names such as SQLite. Empty only when both are empty, and the gate refuses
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
            if !typed.isEmpty {
                return .typedConfirm(objectName: target.confirmationName, reason: mostSevere(typed).reason)
            }
            let worst = mostSevere(asking).reason
            // The number says less than the sharpest warnings do.
            if policy.protection.confirmation == .everyWrite, severity(worst) < severity(.terminateSession) {
                return .confirm(.batch(count: asking.count))
            }
            if asking.allSatisfy(\.reason.isSoftDataDeletion) {
                return .confirm(.deleteBatch(count: asking.count))
            }
            return .confirm(worst)
        }
    }

    // MARK: Policy

    struct Ask: Equatable {
        let reason: DangerReason
        let isTyped: Bool
        /// The name to type; nil asks for the database name.
        let typedName: String?

        /// Reaches beyond the user's own data or empties a whole database, so
        /// no question about a whole file stands in for it.
        var isAskedByItself: Bool { [.dropAccount, .terminateSession, .stopServer, .emptyDatabase, .emptyServer].contains(reason) }

        func level(target: WriteTarget) -> DangerLevel {
            guard isTyped else { return .confirm(reason) }
            if let typedName, !typedName.isEmpty { return .typedConfirm(objectName: typedName, reason: reason) }
            return .typedConfirm(objectName: target.confirmationName, reason: reason)
        }
    }

    static func ask(for operation: ClassifiedOperation, policy: ProtectionPolicy) -> Ask? {
        func confirm(_ reason: DangerReason) -> Ask { Ask(reason: reason, isTyped: false, typedName: nil) }
        func typed(_ reason: DangerReason) -> Ask { Ask(reason: reason, isTyped: true, typedName: operation.typedName) }
        /// Typing a name is what production adds to the strictest level.
        func strict(_ production: DangerReason, elsewhere: DangerReason) -> Ask {
            policy.isProduction ? typed(production) : confirm(elsewhere)
        }

        // Asked on every connection, whatever its level says, so this stands
        // before the levels.
        let fixed: Ask? = switch operation.effect {
        case .schemaDrop(.database): typed(.emptyDatabase)
        case .schemaDrop(.server): typed(.emptyServer)
        case .schemaDrop(.records): confirm(.clearRecords)
        default: nil
        }
        if let fixed { return fixed }

        switch policy.protection.confirmation {
        case .never:
            switch operation.effect {
            case .sessionControl: return confirm(.terminateSession)
            case .serverWide(.stop): return confirm(.stopServer)
            case .accountDrop: return typed(.dropAccount)
            default: return nil
            }
        case .everyWrite:
            switch operation.effect {
            case .read, .statistics, .transactionControl, .sessionState:
                return nil
            case .schemaDrop(.drop):
                return strict(.dropOnProduction, elsewhere: .dropObject)
            case .schemaDrop(.truncate):
                return strict(.truncateOnProduction, elsewhere: .truncateTable)
            case .schemaDrop(.database), .schemaDrop(.server), .schemaDrop(.records):
                return fixed
            case .dataLossDDL:
                return strict(.dropColumn, elsewhere: .dropColumn)
            case .sessionControl:
                return strict(.terminateSession, elsewhere: .terminateSession)
            case .serverWide(.stop):
                return strict(.stopServer, elsewhere: .stopServer)
            case .accountDrop:
                return typed(.dropAccount)
            case .serverWide(.swapDatabases):
                return confirm(.swapDatabases)
            case .dataWrite(.update, hasTopLevelWhere: false):
                return confirm(.updateWithoutWhere)
            case .dataWrite(.delete, hasTopLevelWhere: false):
                return confirm(.deleteWithoutWhere)
            case .unknown:
                return confirm(policy.isProduction ? .unrecognizedOnProduction : .unrecognized)
            case .lockingRead, .dataWrite, .schemaChange, .privilege, .serverSideEffect, .procedural:
                return confirm(policy.isProduction ? .writeOnProduction : .write)
            }
        case .destructive:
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
            case .serverWide(.stop):
                ask = confirm(.stopServer)
            case .serverWide(.swapDatabases):
                ask = confirm(.swapDatabases)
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
        if !typed.isEmpty { return Ask(reason: mostSevere(typed).reason, isTyped: true, typedName: nil) }
        return mostSevere(asks)
    }

    private static func mostSevere(_ asks: [Ask]) -> Ask {
        asks.max { severity($0.reason) < severity($1.reason) } ?? asks[0]
    }

    /// Orders confirm reasons so the sharpest warning is the one shown.
    /// Ties keep the first statement's reason.
    private static func severity(_ reason: DangerReason) -> Int {
        switch reason {
        case .emptyServer: 8
        case .emptyDatabase: 7
        case .updateWithoutWhere, .deleteWithoutWhere, .swapDatabases, .stopServer: 6
        case .terminateSession: 5
        case .unrecognizedOnProduction, .unrecognized: 4
        case .writeOnProduction, .write: 3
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
    /// Statements known up front, of which some stand in a batch that runs
    /// several times, as SQL Server's `GO 5` asks for. Each is listed as
    /// often as it runs, and `counts` has the numbers after `GO`. When one
    /// that is repeated writes, or is not recognized, the run is asked about
    /// once wherever a script is. A batch that only reads is a read.
    case repeatedBatch([String], counts: [Int], target: WriteTarget)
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

    var target: WriteTarget {
        switch self {
        case .sqlStatements(_, let target), .accountCreation(_, _, let target), .sqlStream(_, _, _, let target),
             .externalTool(_, let target), .classified(_, let target), .repeatedBatch(_, _, let target):
            target
        }
    }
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
    public let protection: ConnectionProtection
    public var isProduction: Bool { protection.isProduction }
    /// The tool and its flags, when a client tool runs the file.
    public internal(set) var externalTool: ExternalToolRun?
    /// What reading ahead in the file found; nil when nothing was counted.
    public internal(set) var estimate: WriteEstimate?
    /// What else the person has to know before answering, added by the
    /// surface that asks. The gate does not read it.
    public var note: String?
    /// The values the statements run with, which their text does not show.
    public private(set) var parameters: [TypedParameter] = []
    /// The counts after `GO`, each once.
    public internal(set) var batchRepeats: [Int] = []

    public func showing(_ parameters: [TypedParameter]) -> WritePrompt {
        var prompt = self
        prompt.parameters = parameters
        return prompt
    }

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
    /// Says why a request on a connection in read-only mode was refused
    /// without a question.
    func explain(_ refusal: ReadOnlyRefusal, on target: WriteTarget) async
    /// Asked last, once the prompt was approved and macOS has confirmed the
    /// owner of the Mac where the connection needs that. Both can take long.
    /// False takes the approval back.
    func stillApproves(_ prompt: WritePrompt) async -> Bool
}

extension WritePrompter {
    public func explain(_ refusal: ReadOnlyRefusal, on target: WriteTarget) async {}
    public func stillApproves(_ prompt: WritePrompt) async -> Bool { true }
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

    /// Whether `text`, which does `operations` and is about to run on
    /// `sessionID` under `currentPolicy`, was approved. An approved text
    /// covers as many runs as it appeared in the request; each use is
    /// consumed.
    ///
    /// A script that was asked about covers its statements until it
    /// finishes, except the end of a session and an account drop, which every
    /// level asks about. One that nobody was asked about covers only the soft
    /// deletion confirms, so an UPDATE without WHERE inside it still asks.
    /// Statements that the app writes itself are covered until then either
    /// way: what the policy asks was asked about all of them together.
    func covers(
        _ text: String, operations: [ClassifiedOperation], sessionID: UUID, policy currentPolicy: ProtectionPolicy
    ) -> Bool {
        guard sessionID == self.sessionID, currentPolicy.isMet(by: policy) else { return false }
        // The mode may have been turned on after the approval.
        if currentPolicy.protection.isReadOnly, ReadOnlyMode.refusal(of: operations) != nil { return false }
        if case .script(let wasAsked) = allowance.kind {
            let isCovered = ProtectionGate.asks(in: operations, policy: currentPolicy).allSatisfy { ask in
                !ask.isAskedByItself && (wasAsked || ask.reason.isSoftDataDeletion)
            }
            guard isCovered else { return false }
        }
        return allowance.consume(text)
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
        let kind: Kind

        enum Kind {
            case statements
            case script(wasAsked: Bool)
            /// Written by the app one after another, and approved by what
            /// they do together.
            case ownStatements
        }

        init(statements: [String]) {
            remaining = statements.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            kind = .statements
        }

        init(scriptAskedWith level: DangerLevel) {
            remaining = [:]
            kind = .script(wasAsked: level != .safe)
        }

        init(ownStatements: Void) {
            remaining = [:]
            kind = .ownStatements
        }

        func consume(_ sql: String) -> Bool {
            lock.withLock {
                guard !finished else { return false }
                switch kind {
                case .script, .ownStatements: return true
                case .statements: break
                }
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
    /// when the request needs it. Nil means refused: a write in read-only
    /// mode, which `presenter` explains instead, declined, typed wrong,
    /// a typed confirmation with no name to ask for, or no presenter where
    /// every write asks. Elsewhere a request with no presenter runs, as work
    /// in the background and tests do.
    public static func authorize(
        _ request: WriteRequest, policy: ProtectionPolicy, presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        if policy.protection.isReadOnly, let refusal = ReadOnlyMode.refusal(of: request) {
            await presenter?.explain(refusal, on: request.target)
            return nil
        }
        let target: WriteTarget
        let level: DangerLevel
        let operations: [ClassifiedOperation]
        let allowance: WriteAuthorization.Allowance
        var scriptName: String?
        var byteCount: Int64?
        var externalTool: ExternalToolRun?
        var estimate: WriteEstimate?
        var batchRepeats: [Int] = []
        switch request {
        case .sqlStatements(let statements, let requestTarget), .repeatedBatch(let statements, _, let requestTarget):
            target = requestTarget
            // A repeated batch has each statement once for each round.
            var known: [String: [ClassifiedOperation]] = [:]
            let classified = statements.map { sql -> [ClassifiedOperation] in
                if let operations = known[sql] { return operations }
                let operations = DangerGuard.classify(sql, driver: requestTarget.driver)
                known[sql] = operations
                return operations
            }
            let asked = self.level(for: classified, policy: policy, target: requestTarget)
            if case .repeatedBatch(_, let counts, _) = request {
                batchRepeats = counts
                let writing = zip(statements, classified).filter { ReadOnlyMode.refusal(of: $0.1) != nil }.map(\.0)
                let isWriteRepeated = Set(writing).count < writing.count
                let asksAsScript = asked == .safe && isWriteRepeated && policy.asksBeforeScripts
                level = asksAsScript ? .confirm(.batch(count: writing.count)) : asked
            } else {
                level = asked
            }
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
            level = self.level(forStreamNamed: name, estimate: found, policy: policy, target: requestTarget)
            operations = []
            allowance = .init(scriptAskedWith: level)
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
            target: target, protection: policy.protection
        )
        prompt.externalTool = externalTool
        prompt.estimate = estimate
        prompt.batchRepeats = batchRepeats
        guard await approves(prompt, policy: policy, presenter: presenter) else { return nil }
        return WriteAuthorization(
            sessionID: target.sessionID, policy: policy, allowance: allowance, externalTool: externalTool
        )
    }

    /// On production a script is approved by typing the database name. Rows
    /// going into a table known to be empty overwrite and mix with nothing,
    /// and emptying it again undoes them, so there a click is enough, as it
    /// is for everything off production.
    private static func level(
        forStreamNamed name: String, estimate: WriteEstimate?, policy: ProtectionPolicy, target: WriteTarget
    ) -> DangerLevel {
        guard policy.asksBeforeScripts else { return .safe }
        guard policy.isProduction else {
            guard case .rowImport(let rows)? = estimate else { return .confirm(.script(name: name)) }
            return policy.protection.confirmation == .everyWrite ? .confirm(.importRows(table: rows.table)) : .safe
        }
        guard case .rowImport(let rows)? = estimate else {
            return .typedConfirm(objectName: target.confirmationName, reason: .scriptOnProduction(name: name))
        }
        let reason = DangerReason.importOnProduction(table: rows.table)
        return rows.tableContents == .empty
            ? .confirm(reason) : .typedConfirm(objectName: target.confirmationName, reason: reason)
    }

    /// Every question of the gate is asked here. Where the connection needs
    /// the owner of the Mac, macOS asks for them last, once the request was
    /// shown and confirmed.
    static func approves(_ prompt: WritePrompt, policy: ProtectionPolicy, presenter: (any WritePrompter)?) async -> Bool {
        if prompt.level == .safe { return true }
        if let name = prompt.expectedTypedName, name.isEmpty { return false }
        guard let presenter else {
            // A database is never emptied unasked.
            let emptiesDatabase = prompt.operations.contains { [.schemaDrop(.database), .schemaDrop(.server)].contains($0.effect) }
            return policy.protection.confirmation != .everyWrite && !emptiesDatabase
        }
        switch await presenter.present(prompt) {
        case .declined:
            return false
        case .approved(let typed):
            if let expected = prompt.expectedTypedName, typed != expected { return false }
            if policy.protection.asksForOwner {
                guard await OwnerAuthentication.confirms(OwnerQuestion(prompt)) else { return false }
            }
            return await presenter.stillApproves(prompt)
        }
    }
}

extension ProtectionGate {
    /// Approval of a data file's import that does more than add rows. Built
    /// apart from a script's, which off production can leave each statement to
    /// be asked about on its own: here the app writes them, and one question
    /// names what they do. Replacing the rows of a table is asked about on
    /// every connection that asks before something is deleted, whatever the
    /// switch for soft deletions says.
    static func authorize(
        _ rows: RowImportEstimate, from file: CSVImporter.SourceFile?, policy: ProtectionPolicy, target: WriteTarget,
        presenter: (any WritePrompter)?
    ) async -> WriteAuthorization? {
        guard !policy.protection.isReadOnly else {
            await presenter?.explain(.file, on: target)
            return nil
        }
        let name = file?.name ?? rows.table
        let estimate = WriteEstimate.rowImport(rows)
        let level: DangerLevel
        if estimate.isDestructive, !policy.isProduction, policy.protection.confirmation != .never {
            level = .confirm(.replaceRows(table: rows.table))
        } else {
            level = self.level(forStreamNamed: name, estimate: estimate, policy: policy, target: target)
        }
        var prompt = WritePrompt(
            level: level, operations: [], scriptName: name, byteCount: file?.byteCount, target: target,
            protection: policy.protection
        )
        prompt.estimate = estimate
        guard await approves(prompt, policy: policy, presenter: presenter) else { return nil }
        return WriteAuthorization(sessionID: target.sessionID, policy: policy, allowance: .init(ownStatements: ()))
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
        guard !policy.protection.isReadOnly else {
            await presenter?.explain(.change, on: target)
            return nil
        }
        let approved = WriteAuthorization(sessionID: target.sessionID, policy: policy, allowance: .init(statements: [sql]))
        let operation = ClassifiedOperation(effect: .sessionControl, display: sql, typedName: session.key.id.text)
        guard let presenter, let ask = ask(for: operation, policy: policy) else { return nil }
        var prompt = WritePrompt(
            level: ask.level(target: target), operations: [operation], scriptName: nil, byteCount: nil,
            target: target, protection: policy.protection
        )
        prompt.session = session
        prompt.sessionAction = action
        return await approves(prompt, policy: policy, presenter: presenter) ? approved : nil
    }
}
