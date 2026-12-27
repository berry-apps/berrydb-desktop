import BerryDriverKit
import Synchronization

/// What the owner of the Mac is asked to allow: the connection and the kind
/// of action. The system shows it outside the app, so it holds no statement,
/// no file name and no value.
public struct OwnerQuestion: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case changeData
        case deleteData
        case changeStructure
        case dropObjects
        case changeAccounts
        /// A statement that is not known to be one of the others.
        case runStatement
        case severalStatements(Int)
        /// A script, a backup or a restore.
        case runFile
        case importRows
        case cancelStatement
        case endSession
        /// The connection is to write without this check from now on.
        case turnOff
        /// The saved passwords and settings of the connection, and of that
        /// many others, are to be used as they are stored.
        case useSaved(others: Int)
    }

    public let connectionName: String
    public let action: Action

    public init(connectionName: String, action: Action) {
        self.connectionName = connectionName
        self.action = action
    }

    init(_ prompt: WritePrompt) {
        self.init(connectionName: prompt.target.connectionName, action: Self.action(of: prompt))
    }

    private static func action(of prompt: WritePrompt) -> Action {
        switch prompt.sessionAction {
        case .cancelStatement?: return .cancelStatement
        case .endSession?: return .endSession
        case nil: break
        }
        if case .rowImport? = prompt.estimate { return .importRows }
        if prompt.scriptName != nil { return .runFile }
        let actions = prompt.operations.compactMap { action(of: $0.effect) }
        guard let first = actions.first else { return .runStatement }
        return actions.count == 1 || actions.allSatisfy { $0 == first } ? first : .severalStatements(actions.count)
    }

    /// Nil for what no level asks about.
    private static func action(of effect: WriteEffect) -> Action? {
        switch effect {
        case .read, .statistics, .transactionControl, .sessionState: nil
        case .dataWrite(.delete, _), .schemaDrop(.truncate), .schemaDrop(.database), .schemaDrop(.server): .deleteData
        case .dataWrite: .changeData
        case .dataLossDDL, .schemaChange: .changeStructure
        case .schemaDrop(.drop): .dropObjects
        case .privilege, .accountDrop: .changeAccounts
        case .sessionControl: .endSession
        case .lockingRead, .schemaDrop(.records), .serverSideEffect, .serverWide, .procedural, .unknown: .runStatement
        }
    }
}

/// Asks the system whether the owner of the Mac is there.
public protocol OwnerCheck: Sendable {
    /// True only when the system reported success for this very question. The
    /// check says why it failed; nothing about the answer is kept.
    func confirms(_ question: OwnerQuestion) async -> Bool
    /// False only when the system says that this account has nothing to
    /// confirm with, so that the question can never succeed.
    var isPossible: Bool { get }
}

extension OwnerCheck {
    public var isPossible: Bool { true }
}

/// The check that `ConnectionProtection.asksForOwner` asks for.
public enum OwnerAuthentication {
    private static let installed = Mutex<(any OwnerCheck)?>(nil)
    /// Stands in for the installed check in a task and the tasks it starts, so
    /// that suites which run at the same time do not answer for each other.
    @TaskLocal package static var standIn: (any OwnerCheck)?

    /// Called once by the app at launch.
    public static func install(_ check: any OwnerCheck) {
        installed.withLock { $0 = check }
    }

    /// False without a check, and for work that was cancelled while the
    /// question was open: whoever asked no longer waits for the answer.
    public static func confirms(_ question: OwnerQuestion) async -> Bool {
        guard let check = current else { return false }
        let isConfirmed = await check.confirms(question)
        return isConfirmed && !Task.isCancelled
    }

    /// Without a check nothing says that the question is useless.
    public static var isPossible: Bool { current?.isPossible ?? true }

    private static var current: (any OwnerCheck)? {
        if let standIn { return standIn }
        return installed.withLock { $0 }
    }
}
