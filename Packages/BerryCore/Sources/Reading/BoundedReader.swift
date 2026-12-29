import BerryDriverKit
import Foundation
import Synchronization

/// Reads the rows of tables within limits, on a connection of its own.
///
/// One statement at a time reads rows of a server, for the whole app. A
/// reading in parts lets others have the server between two of them.
public actor BoundedReader {
    /// What a test puts in place of the things that the whole app shares.
    struct Surroundings: Sendable {
        var connections = PlanConnections.reading
        var turns = ServerTurns.shared
        var patience = ReadingConnection.Patience()
        var clock = ReadingClock.system
        var runs = ReadingRuns.shared
    }

    private let id = UUID()
    private let session: Session
    private let around: Surroundings

    public init(session: Session) {
        self.init(session: session, in: Surroundings())
    }

    init(session: Session, in surroundings: Surroundings) {
        self.session = session
        around = surroundings
    }

    /// Reads at once, whether or not anybody takes the results, and gives them
    /// at most four times a second. The last one has an `end`. It comes after
    /// a stop and a failure too, with what was read until then.
    ///
    /// `mark` is that of an earlier result for the same `reading`, and only
    /// `.parts` go on from one. `limits` count anew then.
    ///
    /// The statement that runs is ended on the server by `pause()` and when
    /// the task that takes the results is cancelled. That task hears of no
    /// further result, so only a pause leaves a mark.
    public nonisolated func run(
        _ reading: TableReading, as way: ReadingWay, within limits: ReadingLimits, from mark: ReadingMark? = nil
    ) -> AsyncStream<ReadingResult> {
        let (results, continuation) = AsyncStream.makeStream(of: ReadingResult.self, bufferingPolicy: .bufferingNewest(1))
        let session = self.session.requiring(database: reading.table.catalog)
        let work = around.runs.start(for: id, on: session.id) { [around] run in
            let news = ReadingNews(clock: around.clock) { continuation.yield($0) }
            var connection = ReadingConnection(
                session: session, connections: around.connections, turns: around.turns, patience: around.patience
            )
            connection.onWaitForConnection = { news.waits($0) }
            var steps = ReadingRun(
                reading, as: way, within: limits, on: session, by: connection, telling: news, clock: around.clock
            )
            news.end(with: await steps.result(from: mark))
            // Another window can read on the same connection.
            if around.runs.isLast(leaving: run) { await connection.close() }
            continuation.finish()
        }
        continuation.onTermination = { _ in work.cancel() }
        return results
    }

    /// Ends what this reader reads. The last result comes with a mark where a
    /// reading in parts can go on.
    public func pause() {
        _ = around.runs.cancel { $0.reader == id }
    }

    /// Ends what this reader reads, and closes the connection. After a cost
    /// without a reader, `Session.closeReadingConnection()` does.
    public func close() async {
        await Self.finish(around.runs.cancel { $0.reader == id })
        await ReadingConnection(session: session, connections: around.connections).close()
    }

    /// Ends every reading of a session and closes their connection, when the
    /// last window of the session closes. The session itself can stay open,
    /// and nobody would see the reading or stop it.
    ///
    /// Returns once the server has ended the statement, or after some seconds:
    /// the SSH tunnel or the app can be gone next, and a stop that has not
    /// reached the server by then never does.
    public static func endAll(of session: Session) async {
        await endAll(of: session, in: Surroundings())
    }

    static func endAll(of session: Session, in surroundings: Surroundings) async {
        await stopAll(of: session, in: surroundings)
        await surroundings.connections.closeConnections(of: session.id)
    }

    /// As `endAll(of:)`, for a session whose connections close next.
    static func stopAll(of session: Session, in surroundings: Surroundings = Surroundings()) async {
        await finish(surroundings.runs.cancel { $0.session == session.id })
    }

    /// Not long: a reading that is cancelled does not wait for its statement,
    /// and for a last look at the catalog only `Patience.forTheLastLook`.
    private static func finish(_ works: [Task<Void, Never>]) async {
        for work in works { await work.value }
    }
}

/// The readings that go on in the whole app.
final class ReadingRuns: Sendable {
    struct Run: Sendable {
        let reader: UUID
        let session: UUID
        fileprivate let work: Task<Void, Never>
    }

    static let shared = ReadingRuns()

    private let runs = Mutex<[UUID: Run]>([:])

    /// `work` gets the name of the run, for `isLast(leaving:)`.
    func start(for reader: UUID, on session: UUID, _ work: @escaping @Sendable (UUID) async -> Void) -> Task<Void, Never> {
        let id = UUID()
        // Within the lock, or the work could leave before it is listed.
        return runs.withLock { runs in
            let task = Task { await work(id) }
            runs[id] = Run(reader: reader, session: session, work: task)
            return task
        }
    }

    /// Takes a run off the list. Whether no other one of its session is on it.
    func isLast(leaving id: UUID) -> Bool {
        runs.withLock { runs in
            guard let left = runs.removeValue(forKey: id) else { return true }
            return !runs.values.contains { $0.session == left.session }
        }
    }

    func cancel(where isMeant: (Run) -> Bool) -> [Task<Void, Never>] {
        let works = runs.withLock { runs in runs.values.filter(isMeant).map(\.work) }
        for work in works { work.cancel() }
        return works
    }

    func areGoingOn(in session: UUID) -> Bool { runs.withLock { $0.values.contains { $0.session == session } } }

    var count: Int { runs.withLock { $0.count } }
}

/// The time as a reading sees it.
struct ReadingClock: Sendable {
    /// Since some moment that stays the same.
    var now: @Sendable () -> Duration
    var date: @Sendable () -> Date
    /// Between two parts.
    var rest: @Sendable (Duration) async throws -> Void
    /// Until a result that came too soon after another one is given.
    var pause: @Sendable (Duration) async throws -> Void

    static let system: ReadingClock = {
        let clock = ContinuousClock(), start = clock.now
        return ReadingClock(
            now: { clock.now - start }, date: { Date() }, rest: { try await sleep(for: $0) }, pause: { try await sleep(for: $0) }
        )
    }()
}

/// Gives the results of a reading to whoever takes them, not more often than a
/// person can read them.
final class ReadingNews: Sendable {
    private struct State {
        var latest: ReadingResult?
        /// Whether somebody was given `latest`.
        var isTold = true
        /// Whether it is given after the pause that runs.
        var isDue = false
        var toldAt: Duration?
        var waitsSince: Duration?
        var waited: Duration = .zero
        var isOver = false
    }

    private static let pause: Duration = .milliseconds(250)

    private let state = Mutex(State())
    private let clock: ReadingClock
    private let give: @Sendable (ReadingResult) -> Void

    init(clock: ReadingClock, giving give: @escaping @Sendable (ReadingResult) -> Void) {
        self.clock = clock
        self.give = give
    }

    /// How long the reading has waited for others.
    var waited: Duration { state.withLock { $0.waited } }

    /// Given after a pause when the one before is too fresh, unless a later one
    /// takes its place.
    func tell(_ result: ReadingResult) {
        change { state, _ in
            state.latest = result
            return true
        }
    }

    /// The last result, which is never skipped.
    func end(with result: ReadingResult) {
        state.withLock { state in
            state.isOver = true
            give(result)
        }
    }

    /// The reading waits for another one from now on, or no longer.
    func waits(_ waits: Bool) {
        change { state, now in
            guard waits != (state.waitsSince != nil) else { return false }
            if let since = state.waitsSince { state.waited += now - since }
            state.waitsSince = waits ? now : nil
            state.latest?.isWaiting = waits
            return true
        }
    }

    /// Gives the latest result, now or after the rest of the pause: until the
    /// next one it can be as long as a statement takes. `change` answers
    /// whether there is something to tell.
    private func change(_ change: (inout State, Duration) -> Bool) {
        let now = clock.now()
        let pause = state.withLock { state -> Duration? in
            guard change(&state, now) else { return nil }
            state.isTold = false
            let pause = state.toldAt.map { Self.pause - (now - $0) } ?? .zero
            guard pause > .zero else {
                Self.give(from: &state, at: now, by: give)
                return nil
            }
            guard !state.isDue, !state.isOver else { return nil }
            state.isDue = true
            return pause
        }
        guard let pause else { return }
        Task { [self] in
            try? await clock.pause(pause)
            let now = clock.now()
            state.withLock { state in
                state.isDue = false
                Self.give(from: &state, at: now, by: give)
            }
        }
    }

    private static func give(from state: inout State, at now: Duration, by give: (ReadingResult) -> Void) {
        guard !state.isOver, !state.isTold, let latest = state.latest else { return }
        state.toldAt = now
        state.isTold = true
        give(latest)
    }
}
