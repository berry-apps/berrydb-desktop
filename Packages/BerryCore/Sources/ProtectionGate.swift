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
            databaseName: session.config.database, driver: session.config.driver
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
