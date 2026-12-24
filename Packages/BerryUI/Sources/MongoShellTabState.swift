import BerryCore
import BerryDataSourceKit
import Foundation
import Observation

/// Result of one statement inside a Mongo shell run (mirrors `EditorResult`,
/// one result tab per statement — every statement gets a tab here, unlike
/// SQL's Message/Result split, since every Mongo action either streams
/// documents or gets a synthetic one-row acknowledgement,
/// item 2).
@MainActor
public struct MongoShellResult: Identifiable {
    public let id = UUID()
    public let script: String
    public let buffer = DataSourceResultBuffer()

    public var label: String {
        let flat = script.replacingOccurrences(of: "\n", with: " ")
        return flat.count > 32 ? String(flat.prefix(32)) + "…" : flat
    }
}

/// One Mongo shell query tab (item 2): script text + its
/// per-statement results. Sibling of `EditorDocument` for the SQL side.
@MainActor
@Observable
public final class MongoShellTabState: Identifiable {
    public let id: UUID
    public var title: String
    public var text: String
    public private(set) var results: [MongoShellResult] = []
    public var selectedResultID: MongoShellResult.ID?
    public private(set) var isRunning = false
    public var cursorLocation: Int = 0
    public var pendingFocus = false
 /// Linked saved query, mirrors `EditorDocument.savedQueryID`.
    public var savedQueryID: UUID?
 /// Linked artifact, mirrors `EditorDocument.artifactID`.
    public var artifactID: UUID?
    /// Set when this tab was opened by double-clicking a collection in the
    /// sidebar (`WorkspaceViewModel.openCollection`) so re-clicking the same
    /// collection re-focuses this tab instead of duplicating it. `nil` for a
    /// blank "New Query" tab.
    public var sourceCollectionName: String?
    /// The session passed to the most recent `run(session:applyWrites:)` call,
    /// kept only so `cancel()` can also tell the connection to abort the
    /// in-flight request server-side (`DataSourceConnection.cancelCurrentQuery()`)
    /// — cancelling the local buffer alone stops consumption but leaves the
    /// server-side query running, unlike SQL's `EditorDocument.cancel(session:)`.
    private var lastSession: DataSourceSession?
    /// Cancelled by Stop. The writes ask for that before each document.
    private var runTask: Task<Void, Never>?

    public init(id: UUID = UUID(), title: String, text: String = "") {
        self.id = id
        self.title = title
        self.text = text
        initialText = text
    }

    /// The text as a saved query or an artifact holds it, or as the tab was
    /// opened with.
    var initialText: String
    /// Whether closing the tab loses text: nothing else keeps it.
    var isDirty: Bool { text != initialText && !text.allSatisfy(\.isWhitespace) }

    /// Parses `text` and runs every statement in order against `session`,
    /// stopping at the first failure (mirrors `EditorDocument.runStatements`).
    /// Reads go to `session.connection.query(_:)`. Writes go through the
    /// caller-supplied `applyWrites`
    /// (`WorkspaceViewModel.applyDataSourceWrites`), which approves the
    /// changes of one statement together, so `insertMany` asks once and no
    /// write bypasses the protection gate. An aggregation that writes, one
    /// with a `$out` or `$merge` stage, is approved through `presenter`
    /// before it runs.
    public func run(
        session: DataSourceSession,
        presenter: (any WritePrompter)? = QueryService.writePrompter,
        applyWrites: @escaping ([DataSourceChangeSet]) async -> DataSourceBatchOutcome,
        onComplete: (() -> Void)? = nil
    ) {
        guard !isRunning else { return }
        isRunning = true
        lastSession = session
        results = []
        selectedResultID = nil

        runTask = Task { [weak self] in
            guard let self else { return }
            let statements: [MongoShellStatement]
            do {
                statements = try MongoShellParser.parse(self.text)
            } catch {
                await self.appendAndRun(script: self.text, session: session) { _ in
                    throw error
                }
                self.isRunning = false
                onComplete?()
                return
            }
            guard !statements.isEmpty else {
                self.isRunning = false
                onComplete?()
                return
            }
            for statement in statements {
                if Task.isCancelled { break }
                let state = await self.appendAndRun(script: statement.rawText, session: session) { buffer in
                    let action = try MongoShellResolver.resolve(statement)
                    switch action {
                    case .query(let query):
                        if let stream = await DataSourceWriteGate.stream(query, on: session, presenter: presenter) {
                            buffer.consume(stream)
                            await buffer.waitUntilFinished()
                        } else {
                            buffer.show(DataSourceBatchOutcome(succeeded: 0, outcome: .cancelled), of: 1)
                        }
                    case .write(let change):
                        buffer.show(await applyWrites([change]), of: 1)
                    case .writeMany(let changes):
                        buffer.show(await applyWrites(changes), of: changes.count)
                    }
                }
                if case .failed = state { break }
                if state == .cancelled { break }
            }
            self.isRunning = false
            onComplete?()
        }
    }

    /// Appends one result, runs `body` against its buffer, records history,
    /// and returns the buffer's final state. `body` throwing (a parse/resolve
    /// error) fails the buffer directly — errors never propagate past here.
    @discardableResult
    private func appendAndRun(
        script: String, session: DataSourceSession,
        _ body: @escaping (DataSourceResultBuffer) async throws -> Void
    ) async -> DataSourceResultBuffer.State {
        let result = MongoShellResult(script: script)
        results.append(result)
        if selectedResultID == nil { selectedResultID = result.id }

        let startedAt = Date()
        let clock = ContinuousClock()
        let began = clock.now
        do {
            try await body(result.buffer)
        } catch {
            result.buffer.fail("\(error)")
        }
        selectedResultID = result.id
        Self.recordHistory(
            profileID: session.profileID, sql: script, startedAt: startedAt,
            duration: clock.now - began, buffer: result.buffer
        )
        return result.buffer.state
    }

    public func cancel() {
        runTask?.cancel()
        lastSession?.connection.cancelCurrentQuery()
        results.last?.buffer.cancel()
    }

    private static func recordHistory(
        profileID: UUID?, sql: String, startedAt: Date, duration: Duration, buffer: DataSourceResultBuffer
    ) {
        let status: ExecutedStatement.Status
        var errorMessage: String?
        switch buffer.state {
        case .complete: status = .success
        case .cancelled: status = .cancelled
        case .failed(let message): status = .failed; errorMessage = message
        case .running: return // never reached — callers always await waitUntilFinished first
        }
        QueryService.historySink?.record(ExecutedStatement(
            profileID: profileID, sql: sql, startedAt: startedAt, duration: duration,
            status: status, rowCount: buffer.itemCount, errorMessage: errorMessage
        ))
    }
}
