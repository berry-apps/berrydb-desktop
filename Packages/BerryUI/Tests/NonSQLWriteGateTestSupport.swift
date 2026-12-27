import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryKeyValueKit
import Foundation

@testable import BerryUI

/// Records every prompt the write gate shows and gives one scripted answer.
final class GateTestPrompter: WritePrompter, @unchecked Sendable {
    enum Answer {
        case decline
        case approve
        /// Approves with `text` typed, whatever the prompt asks for.
        case type(String)
    }

    private let lock = NSLock()
    private var recorded: [WritePrompt] = []
    private let answer: Answer

    init(_ answer: Answer) { self.answer = answer }

    var prompts: [WritePrompt] { lock.withLock { recorded } }
    var levels: [DangerLevel] { prompts.map(\.level) }

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        lock.withLock { recorded.append(prompt) }
        switch answer {
        case .decline: return .declined
        case .approve: return .approved(typed: prompt.expectedTypedName)
        case .type(let text): return .approved(typed: text)
        }
    }
}

private struct NoCollectionsIntrospector: DataSourceIntrospector {
    func collections() async throws -> [CollectionRef] { [] }
    func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
}

/// A document store that records what reaches it. An insert whose document
/// has a `reject` field fails, like one the server refuses.
actor GateTestDataSourceConnection: DataSourceConnection {
    struct Rejected: LocalizedError {
        var errorDescription: String? { "rejected by the server" }
    }

    /// `query` is nonisolated, so what it records sits behind a lock.
    private final class QueryLog: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func record() { lock.withLock { count += 1 } }
    }

    nonisolated let id = UUID()
    private nonisolated let queryLog = QueryLog()
    /// How many queries reached the connection.
    nonisolated var queries: Int { queryLog.value }
    private(set) var writes: [DataSourceChangeSet] = []
    private(set) var createdCollections: [String] = []
    struct CreatedUser: Sendable, Equatable {
        let username: String
        let password: String
        let roles: [String]
    }

    private(set) var createdUsers: [CreatedUser] = []
    private(set) var droppedUsers: [String] = []
    private(set) var newPasswords: [String: String] = [:]
    private let passwordFailure: (any Error)?
    /// What every query answers.
    private nonisolated let documents: [BerryDocument]
    /// What every write answers.
    private let affectedCount: Int

    init(
        documents: [BerryDocument] = [.object([("name", .string("ann"))])], passwordFailure: (any Error)? = nil, affectedCount: Int = 1
    ) {
        self.documents = documents
        self.affectedCount = affectedCount
        self.passwordFailure = passwordFailure
    }

    /// The writes as the commands a confirmation shows for them; a change
    /// set is not `Equatable`.
    var commands: [String] { writes.map { DataSourceCommandPreview.render($0, kind: .document) } }

    func listCollections() async throws -> [CollectionRef] { [] }

    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {
        createdCollections.append(ref.name)
    }

    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        queryLog.record()
        return AsyncThrowingStream { continuation in
            continuation.yield(.items(documents))
            continuation.yield(.complete(DataSourceStats(itemsReturned: 1, duration: .zero)))
            continuation.finish()
        }
    }

    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult {
        if case .insert(_, let document) = change, document["reject"] != nil { throw Rejected() }
        writes.append(change)
        return DataSourceWriteResult(affectedCount: affectedCount)
    }

    func createUser(username: String, password: String, roles: [String]) async throws {
        createdUsers.append(CreatedUser(username: username, password: password, roles: roles))
    }

    func dropUser(username: String) async throws {
        droppedUsers.append(username)
    }

    func changePassword(of username: String, to password: String) async throws {
        if let passwordFailure { throw passwordFailure }
        newPasswords[username] = password
    }

    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { NoCollectionsIntrospector() }
    func ping() async -> Bool { true }
    func close() async {}
}

/// A key-value store that records the writes that reach it.
actor GateTestKeyValueConnection: KeyValueConnection {
    nonisolated let id = UUID()
    private(set) var writes: [KeyValueChangeSet] = []
    private let failure: KeyValueWriteError?
    /// How the connection ends before the answer to a write.
    private let loss: KeyValueConnectionError?

    init(failure: KeyValueWriteError? = nil, loss: KeyValueConnectionError? = nil) {
        self.failure = failure
        self.loss = loss
    }

    func selectDatabase(_ index: Int) async throws {}

    func scan(pattern: String, cursor: String?) async throws -> KeyValueScanPage {
        return KeyValueScanPage(entries: [], nextCursor: nil)
    }

    func page(_ key: KeyValueBytes, after next: String?) async throws -> KeyValuePage {
        KeyValuePage(value: .none)
    }

    func ttl(_ key: KeyValueBytes) async throws -> TimeInterval? { nil }
    func memoryUsage(of keys: [KeyValueBytes]) async throws -> [Int?] { keys.map { _ in nil } }
    func openChannel(database: Int, timeLimit: Duration?) async throws -> any KeyValueChannel { throw KeyValueConnectionError.lost }

    func write(_ change: KeyValueChangeSet) async throws {
        if let failure { throw failure }
        writes.append(change)
        if let loss { throw loss }
    }

    nonisolated func cancelCurrentQuery() {}
    func ping() async -> Bool { true }
    func close() async {}
}

enum GateTestSessions {
    static let connectionName = "orders-db"

    static func dataSource(
        _ connection: any DataSourceConnection, isProduction: Bool = false, protection: ConnectionProtection? = nil,
        kind: DataSourceKind = .document
    ) -> DataSourceSession {
        DataSourceSession(
            profileID: nil, isProduction: isProduction, protection: protection, connection: connection, kind: kind,
            capabilities: DataSourceCapabilities(write: true, userManagement: true),
            driverDisplayName: "MongoDB", displayName: connectionName
        )
    }

    static func keyValue(
        _ connection: GateTestKeyValueConnection, isProduction: Bool = false, protection: ConnectionProtection? = nil
    ) -> KeyValueSession {
        KeyValueSession(
            profileID: nil, isProduction: isProduction, protection: protection, connection: connection,
            capabilities: KeyValueCapabilities(write: true, ttl: true),
            driverDisplayName: "Redis", displayName: connectionName, database: 0
        )
    }
}
