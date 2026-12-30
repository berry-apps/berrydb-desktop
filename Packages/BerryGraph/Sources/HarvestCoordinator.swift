import BerryDriverKit
import BerryStore
import Foundation

/// Why a pass was requested, in ascending priority: when every slot is busy,
/// the waiting pass with the highest reason starts first. A statistics
/// refresh waits for a slot as `.statistics`.
public enum HarvestReason: Int, Sendable, Comparable {
    case statistics = 0, ownDDL, userAction

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Why a pass did not complete; the raw value is what the harvest state
/// stores as its last error.
public enum HarvestErrorCode: String, Sendable, Equatable {
    /// No connection could be opened, or it was lost during the pass.
    case connectionFailed = "connection_failed"
    case permissionDenied = "permission_denied"
    case timeout
    case cancelled
    case storeWriteFailed = "store_write_failed"
    case introspectionFailed = "introspection_failed"

    /// Why a reading of the server or a pass ended with `error`. Its words can
    /// hold names and values, and this holds none.
    public init(_ error: any Error) { self = HarvestPass.code(for: error) }
}

public enum HarvestOutcome: Sendable, Equatable {
    /// The pass completed and the stored graph already matched the catalog.
    case unchanged(checkedAt: Date)
    /// The pass completed and changed the stored graph. `changeID` is nil
    /// when the only change was writing definitions of objects already known.
    case updated(changeID: Int64?, added: Int, changed: Int, removed: Int, completed: Int)
    /// Cancelled or failed while reading definitions. The first `detailed` of
    /// `total` objects were written and stay; the rest are read next time.
    case partial(detailed: Int, total: Int)
    case failed(HarvestErrorCode)
    /// An earlier failure set a retry time that this request's reason does not
    /// override, so nothing ran.
    case backingOff(until: Date)
}

/// Runs schema harvest passes for every connection profile: one pass per
/// profile at a time, at most `maxConcurrent` across profiles, and waiting
/// passes served by reason, then by when they were first requested. A
/// statistics refresh takes a slot like a pass and ranks as `.statistics`.
///
/// Coordinators that write one store share a `HarvestPassGate`, which holds
/// those limits across all of them: a pass or a refresh that has its slot
/// here still waits there for a place.
///
/// The actor only schedules. Each pass runs in its own task, so a catalog
/// query or a store transaction never keeps the actor from taking another
/// request or a cancellation.
public actor HarvestCoordinator {
    public typealias IntrospectorProvider = @Sendable (UUID) async throws -> any Introspector

    private typealias Waiter = CheckedContinuation<HarvestOutcome, Never>

    /// A pass that is wanted but not running: the highest reason asked for,
    /// the position of its first request, and everyone waiting for it.
    private struct Wanted {
        var reason: HarvestReason
        /// That of the last request, which is of the session open now.
        var place: String?
        let order: UInt64
        var waiters: [Waiter]
        /// Runs again because the scope changed under an earlier pass; it is
        /// not run a third time.
        var isScopeRetry = false
    }

    private struct Running {
        let task: Task<Void, Never>
        /// Empty once they have the outcome, while the pass still reads rules.
        var waiters: [Waiter]
        let reason: HarvestReason
        let place: String?
        let isScopeRetry: Bool
    }

    private struct Profile {
        /// Waiting for a slot; never set while a pass runs.
        var queued: Wanted?
        var running: Running?
        /// Requests made while a pass runs. The running pass may already have
        /// read the catalog before the change that prompted them, so they get
        /// a pass of their own, one for all of them.
        var followUp: Wanted?
        var consecutiveFailures = 0
        var lastPrune: Date?
        /// When the first pass began whose rules the next one has to read,
        /// because a request ended its reading.
        var rulesOpenSince: Date?
    }

    private let store: BerryStore
    private let provider: IntrospectorProvider
    private let dropConnection: @Sendable (UUID) async -> Void
    private let onRulesRead: @Sendable (UUID) async -> Void
    private let onBaselineChecked: @Sendable (UUID) async -> Void
    private let passGate: HarvestPassGate
    private let maxConcurrent: Int
    private let chunkSize: Int
    private let now: @Sendable () -> Date
    private var profiles: [UUID: Profile] = [:]
    /// Statistics refreshes waiting for a slot, by the position of their
    /// request among all requests; the continuation receives whether the slot
    /// was granted, false when the caller was cancelled first.
    private var waitingStatistics: [UInt64: CheckedContinuation<Bool, Never>] = [:]
    private var idleWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    /// Passes and statistics refreshes holding a slot.
    private var runningCount = 0
    private var requestCount: UInt64 = 0

    /// Retention runs at most this often per profile. It walks the profile's
    /// history indexes, which a pass every minute would repeat for nothing;
    /// history then exceeds the retention limits by at most an hour's worth.
    private static let pruneInterval: TimeInterval = 3_600

    /// A pass that wrote at least this many object and relation rows gives
    /// the store's caches back when it ends. Releasing clears the caches of
    /// every store connection, which the app's next reads fill again, and
    /// waits for reads in flight, so a pass that wrote little keeps them;
    /// memory pressure releases them in any case. Measured with the SQLite
    /// bundled with macOS (3.51.0) and its default 2,000 KiB page cache, the
    /// writer's cache held 511 KiB after a listing that wrote 20 rows, 991 KiB
    /// after 1,000 rows and 1,518 KiB after 2,000, against its bound
    /// (https://www.sqlite.org/pragma.html#pragma_cache_size).
    static let memoryReleaseRows = 1_000

    /// `dropConnection` is called with a pass's profile when the pass failed
    /// getting its connection or reading the catalog through it. A provider
    /// that caches connections drops that profile's there: a server, a
    /// pooler or an SSH tunnel closes an idle connection on its own schedule,
    /// and every later pass would otherwise fail on the dead one. A pass that
    /// was cancelled, timed out or failed writing the store keeps it.
    ///
    /// `onRulesRead` is called when a pass stored rules or facts of the
    /// database, which is after its waiters had their outcome.
    /// `onBaselineChecked` is called after each check against the baseline of
    /// the profile, also one that did not finish.
    public init(
        store: BerryStore,
        introspector: @escaping IntrospectorProvider,
        dropConnection: @escaping @Sendable (UUID) async -> Void = { _ in },
        onRulesRead: @escaping @Sendable (UUID) async -> Void = { _ in },
        onBaselineChecked: @escaping @Sendable (UUID) async -> Void = { _ in },
        maxConcurrent: Int = 2,
        chunkSize: Int = 500,
        passGate: HarvestPassGate = HarvestPassGate(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        precondition(maxConcurrent > 0 && chunkSize > 0, "a coordinator needs a slot and a non-empty chunk")
        self.store = store
        self.provider = introspector
        self.dropConnection = dropConnection
        self.onRulesRead = onRulesRead
        self.onBaselineChecked = onBaselineChecked
        self.passGate = passGate
        self.maxConcurrent = maxConcurrent
        self.chunkSize = chunkSize
        self.now = now
    }

    /// Returns the outcome of the pass that serves this request.
    ///
    /// Coalesced: a request for a profile with a running pass waits for a
    /// single follow-up pass carrying the highest requested reason, and a
    /// request for a profile whose pass is still queued joins that pass.
    ///
    /// A pass whose scope is changed while it runs writes nothing more and is
    /// run once again over the new scope; its waiters receive that pass's
    /// outcome.
    ///
    /// `place` is where the session leads that the pass reads through, for the
    /// history. Without it the history gets that of the saved connection.
    public func request(_ reason: HarvestReason, for profileID: UUID, place: String? = nil) async -> HarvestOutcome {
        await withCheckedContinuation { waiter in
            var profile = profiles[profileID] ?? Profile()
            if let running = profile.running {
                profile.followUp = joining(profile.followUp, reason, place, waiter)
                // What is left of that pass is reading rules, which the pass
                // asked for here does again.
                if running.waiters.isEmpty { running.task.cancel() }
            } else {
                profile.queued = joining(profile.queued, reason, place, waiter)
            }
            profiles[profileID] = profile
            startQueued()
        }
    }

    /// Refreshes the profile's statistics rows from `connection`, which should
    /// be the metadata connection, and returns when it is done.
    ///
    /// The refresh takes one of the same `maxConcurrent` slots a pass takes, at
    /// the `.statistics` priority, so a pass the user or the schema is waiting
    /// on starts first and a refresh never makes a third piece of work.
    ///
    /// Statistics are best effort: a query the engine refuses becomes a gap,
    /// which is stored with the rows. A refresh whose index query fails while
    /// its table query succeeds replaces the stored index counters with none. A
    /// refresh that reads no rows keeps the stored ones rather than erasing
    /// them over a transient failure, so a scope that lists no tables keeps its
    /// old statistics until a refresh returns some. When the server refused it,
    /// that is stored beside them (`BerryStore.noteStatisticsFailure`).
    /// Cancelling the calling task stops the refresh and writes nothing,
    /// whether it is still waiting for a slot or already reading.
    ///
    /// `place` is where `connection` leads, for the history of the statistics
    /// (`BerryStore.replaceSchemaStats`), which has none without it.
    ///
    /// Returns whether the stored statistics were replaced.
    @discardableResult
    public func requestStatistics(
        for profileID: UUID, place: String?, connection: any DriverConnection, driver: DriverID, scope: SchemaScope
    ) async -> Bool {
        requestCount += 1
        let ticket = requestCount
        let granted: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                waitingStatistics[ticket] = waiter
                startQueued()
            }
        } onCancel: {
            Task { await self.dropWaitingStatistics(ticket) }
        }
        guard granted else { return false }
        guard !Task.isCancelled else {
            releaseSlot()
            return false
        }
        // Detached for the same reason a pass is: the store transaction must
        // not run on this actor. It takes a place at the gate as a pass does,
        // without excluding the profile's pass, whose writes it never touches.
        let gate = passGate
        let work = Task.detached { [store, now] () -> Bool in
            guard (try? await gate.enter(profileID: nil)) != nil else { return false }
            let startedAt = now()
            let reading = await StatsHarvester.harvest(
                profileID: profileID, connection: connection, driver: driver, scope: scope, now: startedAt
            )
            let gaps = (try? JSONEncoder().encode(reading.gaps)).map { String(decoding: $0, as: UTF8.self) }
            var replaced = false
            if Task.isCancelled {
                // What it read says nothing about the server.
            } else if !reading.rows.isEmpty {
                replaced = (try? store.replaceSchemaStats(
                    profileID: profileID, place: place, rows: reading.rows, countedAt: reading.countedAt, gaps: gaps,
                    keepsSizes: reading.areSizesRefused, isPartial: reading.leavesOutTables
                )) != nil
            } else if let place, StatsHarvester.reads(driver) {
                try? store.noteStatisticsFailure(
                    profileID: profileID, place: place, at: startedAt, gaps: reading.gaps.isEmpty ? nil : gaps
                )
            }
            await gate.leave(profileID: nil)
            return replaced
        }
        let replaced = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        releaseSlot()
        return replaced
    }

    /// Stops the profile's running pass, whose waiters then receive what it
    /// managed to write, and drops its queued and follow-up passes, whose
    /// waiters receive `.failed(.cancelled)`. Statistics refreshes are not
    /// covered; they stop when the task that requested them is cancelled.
    public func cancel(profileID: UUID) {
        guard var profile = profiles[profileID] else { return }
        profile.running?.task.cancel()
        let dropped = (profile.queued?.waiters ?? []) + (profile.followUp?.waiters ?? [])
        profile.queued = nil
        profile.followUp = nil
        profiles[profileID] = profile
        for waiter in dropped { waiter.resume(returning: .failed(.cancelled)) }
        resumeIdleWaiters(of: profileID)
    }

    /// Returns once no pass of the profile runs or waits. What a pass reads
    /// after its waiters had their outcome is stored by then.
    public func waitUntilIdle(profileID: UUID) async {
        guard !isIdle(profileID: profileID) else { return }
        await withCheckedContinuation { idleWaiters[profileID, default: []].append($0) }
    }

    /// Whether no pass of the profile runs or waits.
    public func isIdle(profileID: UUID) -> Bool {
        profiles[profileID]?.running == nil && profiles[profileID]?.queued == nil
    }

    /// Reads the store while no pass of the profile writes to it, neither one
    /// of this coordinator nor one of another that shares its gate.
    public func betweenPasses<T: Sendable>(of profileID: UUID, _ read: @escaping @Sendable () throws -> T) async throws -> T {
        try await passGate.enter(profileID: profileID)
        let result = await Task.detached(priority: .userInitiated) { Result { try read() } }.value
        await passGate.leave(profileID: profileID)
        return try result.get()
    }

    private func resumeIdleWaiters(of profileID: UUID) {
        guard isIdle(profileID: profileID) else { return }
        for waiter in idleWaiters.removeValue(forKey: profileID) ?? [] { waiter.resume() }
    }

    /// Cancels every profile as `cancel(profileID:)` does, so statistics
    /// refreshes are not covered either.
    public func cancelAll() {
        for profileID in profiles.keys { cancel(profileID: profileID) }
    }

    /// Requests waiting for a slot, passes and statistics refreshes alike; lets
    /// a test make requests in a known order.
    var waitingCount: Int {
        profiles.values.reduce(waitingStatistics.count) {
            $0 + ($1.queued?.waiters.count ?? 0) + ($1.followUp?.waiters.count ?? 0)
        }
    }

    private func joining(_ wanted: Wanted?, _ reason: HarvestReason, _ place: String?, _ waiter: Waiter) -> Wanted {
        guard var wanted else {
            requestCount += 1
            return Wanted(reason: reason, place: place, order: requestCount, waiters: [waiter])
        }
        wanted.reason = max(wanted.reason, reason)
        wanted.place = place
        wanted.waiters.append(waiter)
        return wanted
    }

    private func startQueued() {
        while runningCount < maxConcurrent, let next = nextQueued() {
            switch next {
            case .pass(let profileID):
                start(profileID)
            case .statistics(let ticket):
                runningCount += 1
                waitingStatistics.removeValue(forKey: ticket)?.resume(returning: true)
            }
        }
    }

    private enum Next {
        case pass(UUID)
        case statistics(UInt64)
    }

    /// The waiting piece of work that goes next: the highest reason, and among
    /// equal reasons the earliest request. A refresh waits as `.statistics`.
    private func nextQueued() -> Next? {
        var best: (next: Next, reason: HarvestReason, order: UInt64)?
        func consider(_ next: Next, _ reason: HarvestReason, _ order: UInt64) {
            if let current = best, reason < current.reason || (reason == current.reason && order > current.order) {
                return
            }
            best = (next, reason, order)
        }
        for (profileID, profile) in profiles {
            if let wanted = profile.queued { consider(.pass(profileID), wanted.reason, wanted.order) }
        }
        for ticket in waitingStatistics.keys { consider(.statistics(ticket), .statistics, ticket) }
        return best?.next
    }

    private func dropWaitingStatistics(_ ticket: UInt64) {
        waitingStatistics.removeValue(forKey: ticket)?.resume(returning: false)
    }

    private func releaseSlot() {
        runningCount -= 1
        startQueued()
    }

    private func start(_ profileID: UUID) {
        guard var profile = profiles[profileID], let wanted = profile.queued else { return }
        let startedAt = now()
        let pass = HarvestPass(
            store: store, introspector: provider, chunkSize: chunkSize, now: now,
            profileID: profileID, reason: wanted.reason, place: wanted.place,
            consecutiveFailures: profile.consecutiveFailures,
            pruneDue: profile.lastPrune.map { startedAt.timeIntervalSince($0) >= Self.pruneInterval } ?? true,
            rulesOpenSince: profile.rulesOpenSince
        )
        // Detached so the pass never runs on this actor, whatever isolation
        // the caller's context would otherwise give the task. The gate covers
        // the whole pass, from reading the stored state to recording the
        // check, so a pass of another coordinator on the profile starts from
        // what this one wrote.
        let gate = passGate
        let dropConnection = dropConnection
        let onRulesRead = onRulesRead
        let onBaselineChecked = onBaselineChecked
        let task = Task.detached { [self] in
            let result: PassResult
            var reading = RulesReading()
            var isChecked = false
            do {
                try await gate.enter(profileID: profileID)
                result = await pass.run()
                // Whoever waits for the schema does not wait for the rules,
                // which take several queries more over the whole catalog. They
                // are read in the same place, so passes still do not overlap.
                if result.readsRules, await deliver(profileID, result.outcome) {
                    reading = await pass.readRules(after: result)
                    await pass.readFacts(after: result, &reading)
                    if reading.isChanged || reading.hasNewFacts { await onRulesRead(profileID) }
                    // In the same place, so that no other pass writes the
                    // schema while it is compared.
                    isChecked = pass.checkBaseline(after: result, reading)
                } else if !result.readsRules {
                    isChecked = pass.checkBaseline(after: result, reading)
                }
                await gate.leave(profileID: profileID)
                if isChecked { await onBaselineChecked(profileID) }
                // After the place is given back: closing a connection whose
                // peer is gone can take a while, and holds nothing the next
                // pass needs.
                if result.failure == .connectionFailed || result.failure == .introspectionFailed {
                    await dropConnection(profileID)
                }
            } catch {
                // Cancelled while it waited for a place: nothing was read or
                // written, so nothing is recorded either.
                result = PassResult(outcome: .failed(.cancelled), isFailure: false, prunedAt: nil)
            }
            await finish(profileID, result, isRulesReadingComplete: reading.isComplete)
        }
        profile.queued = nil
        profile.running = Running(
            task: task, waiters: wanted.waiters, reason: wanted.reason, place: wanted.place, isScopeRetry: wanted.isScopeRetry
        )
        profiles[profileID] = profile
        runningCount += 1
    }

    /// Gives the pass's waiters their outcome before the pass is over.
    /// Returns false when another request waits already: its pass reads the
    /// rules.
    private func deliver(_ profileID: UUID, _ outcome: HarvestOutcome) -> Bool {
        let waiters = profiles[profileID]?.running?.waiters ?? []
        profiles[profileID]?.running?.waiters = []
        for waiter in waiters { waiter.resume(returning: outcome) }
        return profiles[profileID]?.followUp == nil
    }

    private func finish(_ profileID: UUID, _ result: PassResult, isRulesReadingComplete: Bool) {
        guard var profile = profiles[profileID], let running = profile.running else { return }
        profile.running = nil
        runningCount -= 1
        switch result.outcome {
        case .unchanged, .updated: profile.consecutiveFailures = 0
        case .partial, .failed, .backingOff: if result.isFailure { profile.consecutiveFailures += 1 }
        }
        if let prunedAt = result.prunedAt { profile.lastPrune = prunedAt }
        // Checked here rather than in the pass, so a cancel that lands after
        // the refused write, while the pass reports back, still stands.
        if result.scopeChanged, !running.isScopeRetry, !running.task.isCancelled {
            // The pass's waiters, and every request made meanwhile, are served
            // by one pass over the new scope instead of an outcome that
            // describes nothing.
            requestCount += 1
            var retry = Wanted(
                reason: running.reason, place: running.place, order: requestCount, waiters: running.waiters, isScopeRetry: true
            )
            if let followUp = profile.followUp {
                retry.reason = max(retry.reason, followUp.reason)
                retry.place = followUp.place
                retry.waiters += followUp.waiters
            }
            profile.queued = retry
            profile.followUp = nil
            profiles[profileID] = profile
            startQueued()
            return
        }
        // Only a pass that follows at once reads the rules of this one. Later
        // on, what differs can have changed in the meantime.
        if isRulesReadingComplete || profile.followUp == nil {
            profile.rulesOpenSince = nil
        } else if profile.rulesOpenSince == nil {
            profile.rulesOpenSince = result.checkedAt
        }
        profile.queued = profile.followUp
        profile.followUp = nil
        profiles[profileID] = profile
        for waiter in running.waiters { waiter.resume(returning: result.outcome) }
        startQueued()
        resumeIdleWaiters(of: profileID)
    }
}

private struct PassResult: Sendable {
    let outcome: HarvestOutcome
    /// Whether the pass failed for a reason other than cancellation, so the
    /// next failure backs off longer.
    let isFailure: Bool
    let prunedAt: Date?
    /// Whether a write was refused because the scope changed during the pass.
    var scopeChanged = false
    /// Why the pass stopped, when it failed; a partial outcome does not say.
    var failure: HarvestErrorCode?
    /// When the pass began, under which its change is recorded.
    var checkedAt: Date?
    /// The start of the last whole pass before it, as it is stored.
    var previousCheckAt: Date?
    /// The catalog's version is the one of the pass before.
    var isSameVersion = false
    /// What the pass read with.
    var introspector: (any Introspector)?

    /// A pass that stopped half-way has nothing to add rules to.
    var readsRules: Bool {
        switch outcome {
        case .unchanged, .updated: true
        case .partial, .failed, .backingOff: false
        }
    }
}

/// What came of reading the rules, and then the facts of the database, after
/// a pass.
private struct RulesReading: Sendable {
    /// It stored some.
    var isChanged = false
    var isComplete = false
    /// Why one of the two stopped.
    var failure: HarvestErrorCode?
    var hasNewFacts = false
}

/// What a pass wrote before it stopped, kept outside the throwing work so a
/// failure can report and finish it.
private struct PassProgress {
    var listing: SchemaListingOutcome?
    var changeID: Int64?
    var changed = 0
    var completed = 0
    /// Relations taken from table details, for an engine without bulk
    /// introspection; a bulk engine's relations are counted by the listing.
    var relationsAdded = 0
    var relationsRemoved = 0
    var detailed = 0
    var total = 0
    var isSameVersion = false
    var introspector: (any Introspector)?

    /// Object and relation rows the pass inserted, closed or completed; a new
    /// version closes one row and inserts another.
    var rowsWritten: Int {
        let listed = (listing?.added ?? 0) + (listing?.removed ?? 0)
            + (listing?.relationsAdded ?? 0) + (listing?.relationsRemoved ?? 0)
        return listed + changed * 2 + completed + relationsAdded + relationsRemoved
    }
}

/// A failure of the introspector provider: the connection could not be had.
private struct ProviderFailure: Error {
    let underlying: any Error
}

/// A failure of a store call. Errors are attributed to the store by where
/// they were thrown, because the store throws both its own errors and its
/// database library's, and this module does not depend on that library.
private struct StoreFailure: Error {
    let underlying: any Error
}

/// One pass over one profile's catalog: the version token, then the listing
/// with fingerprints, then the definitions of the objects whose fingerprint
/// moved, one chunk per store transaction.
struct HarvestPass: Sendable {
    let store: BerryStore
    let introspector: HarvestCoordinator.IntrospectorProvider
    let chunkSize: Int
    let now: @Sendable () -> Date
    let profileID: UUID
    let reason: HarvestReason
    /// Where the session leads that is read, as in `PassScope`.
    let place: String?
    let consecutiveFailures: Int
    let pruneDue: Bool
    /// When the first of the passes just before this one began whose rules
    /// were not read to the end.
    let rulesOpenSince: Date?

    /// Above this many objects a whole-catalog pass is long enough that the
    /// user is asked to pick the schemas to index.
    static let selectSchemasThreshold = 20_000
    static let historyRetention: TimeInterval = 90 * 86_400
    static let historyCap = 50_000

    fileprivate func run() async -> PassResult {
        var progress = PassProgress()
        let state: SchemaGraphStateRecord?
        do {
            state = try stored { try store.schemaGraphState(profileID: profileID) }
        } catch {
            return failed(error, progress: progress)
        }
        let checkedAt = now()
        // A user or an own DDL statement is waiting on this pass; only a pass
        // asked for with the background reason respects the backoff.
        if reason < .ownDDL, let retryAfter = state?.retryAfter, retryAfter > checkedAt {
            return PassResult(outcome: .backingOff(until: retryAfter), isFailure: false, prunedAt: nil)
        }
        defer {
            store.checkpoint()
            if progress.rowsWritten >= HarvestCoordinator.memoryReleaseRows { store.releaseMemory() }
        }
        do {
            let outcome = try await harvest(state: state, checkedAt: checkedAt, progress: &progress)
            return PassResult(
                outcome: outcome, isFailure: false, prunedAt: pruneDue ? prune(at: checkedAt) : nil,
                checkedAt: checkedAt, previousCheckAt: state?.lastCheckedAt, isSameVersion: progress.isSameVersion,
                introspector: progress.introspector
            )
        } catch {
            return failed(error, progress: progress)
        }
    }

    /// Reads the rules of the stored objects, those without any first, and
    /// returns whether it stored some. The fingerprints do not see a check, a
    /// comment or the body of a view, so every pass over a changed or unknown
    /// catalog reads all of them again, and so does a refresh by hand. So does
    /// one over an unchanged catalog when the pass before did not read them to
    /// the end: its version was stored before they were read.
    ///
    /// Rules that changed since the last reading are recorded under the change
    /// of this pass, or of the one before it that did not get to them. Not
    /// part of its outcome: what could not be read stays as it was, an object
    /// without rules saying so, and the next pass tries again.
    fileprivate func readRules(after result: PassResult) async -> RulesReading {
        guard let reader = result.introspector as? any TableRulesReading else { return RulesReading(isComplete: true) }
        var reading = RulesReading()
        do {
            let state = try store.schemaGraphState(profileID: profileID)
            let isLastReadingWhole = state?.rulesCheckedAt == result.previousCheckAt
            let onlyMissing = result.isSameVersion && isLastReadingWhole && reason < .userAction
            let scope = PassScope(selectedSchemas: state?.selectedSchemas, place: place)
            let objects = try store.schemaObjectsByRules(profileID: profileID)
                .filter { !(onlyMissing && $0.hasRules) }.map(\.object)
            let looks = TableLooks()
            let engine = try store.engine(ofProfile: profileID)
            for start in stride(from: 0, to: objects.count, by: chunkSize) {
                try Task.checkCancellation()
                let chunk = objects[start..<min(start + chunkSize, objects.count)]
                var read = try await rules(of: chunk, from: reader, looks)
                try Task.checkCancellation()
                // The rules take several statements, and the first ones say
                // which tables there are. A table dropped after them has only
                // some of its rules, which would be recorded as a change right
                // before the one that removes it. A table that a second reading
                // still finds was there until the end of the first. The second
                // can lose a part in the same way, so only its names are used,
                // and it takes nothing from `looks`.
                let changed = try changedObjects(in: read, on: engine)
                if !changed.isEmpty {
                    let present = try await withCatalogReads(on: reader) {
                        try await reader.rulesWithoutKeys(of: Array(changed), looks: TableLooks(0))
                    }
                    try Task.checkCancellation()
                    read.removeAll { record in
                        let ref = Self.ref(of: record)
                        return changed.contains(ref) && present[ref] == nil
                    }
                }
                let history = result.checkedAt.map {
                    BerryStore.RulesHistory(
                        now: $0, readAt: now(), openSince: rulesOpenSince,
                        difference: { before, after in Self.difference(before, after, on: engine) }
                    )
                }
                if try store.applySchemaRules(profileID: profileID, rules: read, scope: scope, history: history) { reading.isChanged = true }
            }
            try store.updateSchemaGraphState(profileID: profileID) { $0.rulesCheckedAt = result.checkedAt }
            reading.isComplete = true
        } catch {
            reading.failure = Self.code(for: error)
        }
        store.checkpoint()
        return reading
    }

    /// Reads what is known of the database itself, for a later comparison with
    /// this time: when nothing is known yet, and else with a catalog that
    /// changed, a refresh by hand or a check of the baseline that did not
    /// finish, which these facts may have been missing from. Like the rules it
    /// is no part of the outcome.
    fileprivate func readFacts(after result: PassResult, _ reading: inout RulesReading) async {
        guard let reader = result.introspector as? any CatalogFactsReading, let checkedAt = result.checkedAt, !Task.isCancelled else {
            return
        }
        guard let isKnown = try? store.hasCatalogFacts(profileID: profileID) else { return }
        do {
            let check = (try? SchemaBaselines(store: store).baseline(of: profileID))?.check
            let isOpen = check?.problem != nil
            guard !isKnown || !result.isSameVersion || reason >= .userAction || isOpen else { return }
            let scope = Self.scope(selected: try store.schemaGraphState(profileID: profileID)?.selectedSchemas)
            let facts = try await withCatalogReads(on: reader) { try await reader.catalogFacts(scope: scope) }
            try Task.checkCancellation()
            reading.hasNewFacts = try store.recordCatalogFacts(try facts.json(), profileID: profileID, at: checkedAt)
        } catch {
            // An account that never had the right to them is no reason to call
            // each later check of a baseline unfinished.
            let code = Self.code(for: error)
            if isKnown || code != .permissionDenied { reading.failure = reading.failure ?? code }
        }
    }

    /// Compares what the pass stored with the baseline of the profile. Returns
    /// whether there is a baseline and something was noted about it. A pass
    /// that was cancelled says nothing about the schema.
    fileprivate func checkBaseline(after result: PassResult, _ reading: RulesReading) -> Bool {
        guard !Task.isCancelled, !result.scopeChanged else { return false }
        let baselines = SchemaBaselines(store: store)
        do {
            guard try baselines.baseline(of: profileID) != nil else { return false }
            if let failure = result.failure ?? reading.failure {
                guard failure != .cancelled else { return false }
                try baselines.noteFailure(failure, of: profileID, at: now())
                return true
            }
            guard result.readsRules, let checkedAt = result.checkedAt else { return false }
            var isUnchanged = false
            if case .unchanged = result.outcome { isUnchanged = !reading.isChanged && !reading.hasNewFacts && reason < .userAction }
            if isUnchanged, try baselines.noteUnchanged(since: result.previousCheckAt, of: profileID, at: checkedAt) { return true }
            return try baselines.checkRecorded(profileID, at: checkedAt) != nil
        } catch is CancellationError {
            return false
        } catch SchemaBaselines.Refusal.unreadable {
            // Nothing is written over what a later version of the app wrote.
            return true
        } catch {
            return (try? baselines.note(.notCompared, of: profileID, at: now())) != nil
        }
    }

    /// Rules an earlier version of the app wrote in another shape cannot be
    /// compared, so the next reading starts over.
    private static func difference(
        _ before: String, _ after: String, on engine: SchemaSnapshot.Engine?
    ) -> BerryStore.RulesDifference {
        guard let old = TableRules(json: before), let new = TableRules(json: after) else { return .none }
        let changes = TableRuleChange.all(from: old, to: new, on: engine)
        if changes.isEmpty { return .none }
        return changes.allSatisfy(\.isAnotherKey) ? .onlyKeys : .rules
    }

    private static func ref(of record: SchemaRulesRecord) -> TableRef { TableRef(database: record.database, name: record.name) }

    /// The objects whose rules would be recorded as a change of those that are
    /// stored. The first reading of an object is none.
    private func changedObjects(in rules: [SchemaRulesRecord], on engine: SchemaSnapshot.Engine?) throws -> Set<TableRef> {
        func key(_ record: SchemaRulesRecord) -> SchemaObjectKey {
            SchemaObjectKey(database: record.database, name: record.name, kind: record.kind)
        }
        let stored = try store.schemaRules(profileID: profileID, names: rules.map(\.name), withOutdated: true)
        let texts = Dictionary(stored.map { (key($0), $0.rules) }, uniquingKeysWith: { first, _ in first })
        let changed = rules.filter { record in
            guard let before = texts[key(record)], before != record.rules else { return false }
            return Self.difference(before, record.rules, on: engine) != .none
        }
        return Set(changed.map(Self.ref))
    }

    private func rules(
        of objects: ArraySlice<SchemaListedObject>, from reader: any TableRulesReading, _ looks: TableLooks
    ) async throws -> [SchemaRulesRecord] {
        let refs = objects.map { TableRef(database: $0.database, name: $0.name) }
        // A transaction of its own for each chunk, so none stays open over
        // the whole catalog.
        var rules = try await withCatalogReads(on: reader) { try await reader.tableRules(refs, looks: looks) }
        if let typed = reader as? any ColumnTypeReading {
            for (ref, columns) in try await typed.columnTypes(of: refs) { rules[ref]?.take(typesOf: columns) }
        }
        return try zip(objects, refs).compactMap { object, ref in
            guard let rules = rules[ref] else { return nil }
            return SchemaRulesRecord(
                database: object.database, name: object.name, kind: object.kind, rules: try rules.withoutPasswords().json()
            )
        }
    }

    private func harvest(
        state: SchemaGraphStateRecord?, checkedAt: Date, progress: inout PassProgress
    ) async throws -> HarvestOutcome {
        let introspector: any Introspector
        do {
            introspector = try await self.introspector(profileID)
        } catch let error as CancellationError {
            throw error
        } catch {
            throw ProviderFailure(underlying: error)
        }
        progress.introspector = introspector
        // A bounded Postgres metadata connection reads the whole pass in one
        // transaction, rolled back when the pass fails or is cancelled.
        return try await withCatalogReads(on: introspector) {
            try await read(introspector, state: state, checkedAt: checkedAt, progress: &progress)
        }
    }

    private func read(
        _ introspector: any Introspector, state: SchemaGraphStateRecord?, checkedAt: Date, progress: inout PassProgress
    ) async throws -> HarvestOutcome {
        let scope = Self.scope(selected: state?.selectedSchemas)
        // Every write below is refused once the stored scope is another, so a
        // pass over the old scope cannot bring back what the new one left out.
        let passScope = PassScope(selectedSchemas: state?.selectedSchemas, place: place)

        // Read before the listing, so a change made while the pass lists is
        // newer than the token stored at the end and the next pass lists again.
        let token = try await introspector.schemaVersionToken(scope: scope)
        try Task.checkCancellation()
        let bulk = introspector.bulkIntrospection
        // An earlier version of the app that opened this store since wrote
        // relations without the key they belong to.
        let hasKeys = try !bulk || stored { try !store.hasSchemaRelationsWithoutKey(profileID: profileID) }
        if let token, token == state?.versionToken, state?.lastCheckedAt != nil, hasKeys {
            // The token does not move with a right that is granted, so a
            // refresh by hand reads the sources of the views again.
            let viewsChanged: Bool
            if reason == .userAction {
                viewsChanged = try await readViewSources(introspector, scope: scope, passScope: passScope, changeID: nil).isChanged
            } else {
                viewsChanged = false
            }
            try stored {
                try store.updateSchemaGraphState(profileID: profileID, scope: passScope) { state in
                    Self.markChecked(&state, at: checkedAt)
                    if viewsChanged { state.lastChangedAt = checkedAt }
                }
            }
            progress.isSameVersion = true
            return viewsChanged
                ? .updated(changeID: nil, added: 0, changed: 0, removed: 0, completed: 0) : .unchanged(checkedAt: checkedAt)
        }

        // Without bulk introspection, listing foreign keys reads every table's
        // detail, which the detail reads below repeat; the relations are taken
        // from those reads instead, and the listing leaves relations alone.
        //
        // The keys come first: a table dropped between the two reads is then
        // left out by the second one. The other way round it would be listed
        // without its keys, which the history records as a change.
        var keys = try await bulk ? introspector.foreignKeys(scope: scope) : []
        try Task.checkCancellation()
        let summaries = try await introspector.objectSummaries(scope: scope)
        try Task.checkCancellation()
        let listed = Set(summaries.map(\.ref))
        if keys.contains(where: { !listed.contains($0.source) }) {
            // Of a table that was dropped, or of one that is never listed: a
            // partition on PostgreSQL can have a key of its own, and a database
            // with such a partition reads its keys twice in every pass that
            // lists. The key of a table created after the listing is only in
            // the second answer, and comes with its table in the next pass.
            //
            // Only the table that has a key is looked at. When the one it
            // points to is dropped with CASCADE between the two reads, the next
            // pass records that the key is gone, and a table created with a key
            // between them gets its key in the next pass.
            let present = Set(try await introspector.foreignKeys(scope: scope))
            try Task.checkCancellation()
            keys = keys.filter { listed.contains($0.source) || present.contains($0) }
        }
        let relations = bulk ? Self.listedRelations(keys) : nil
        let objects = summaries.map {
            SchemaListedObject(database: $0.ref.database, name: $0.ref.name, kind: $0.kind.rawValue, fingerprint: $0.fingerprint)
        }
        // The listing is complete here, so removals are recorded now; a pass
        // that stops during the detail reads still records every drop it saw.
        let listing = try stored {
            try store.applySchemaListing(
                profileID: profileID, objects: objects, relations: relations, now: checkedAt, scope: passScope
            )
        }
        progress.listing = listing
        progress.changeID = listing.changeID
        let hint = objects.count > Self.selectSchemasThreshold && scope == .allUserSchemas ? "selectSchemas" : nil
        if hint != state?.hint {
            try stored { try store.updateSchemaGraphState(profileID: profileID, scope: passScope) { $0.hint = hint } }
        }

        // Without bulk introspection the fingerprints prove nothing, so every
        // object is read again.
        let needed = bulk ? listing.detailNeeded : objects
        progress.total = needed.count
        var detailRelations: [SchemaListedRelation] = []
        for start in stride(from: 0, to: needed.count, by: chunkSize) {
            try Task.checkCancellation()
            let chunk = needed[start..<min(start + chunkSize, needed.count)]
            let details = try await introspector.tableDetails(chunk.map { TableRef(database: $0.database, name: $0.name) })
            let writes = try Self.detailWrites(for: chunk, details: details)
            if !bulk { detailRelations += details.flatMap(Self.relations(of:)) }
            if !writes.isEmpty {
                let outcome = try stored {
                    try store.applySchemaDetails(
                        profileID: profileID, details: writes, now: checkedAt, changeID: progress.changeID, scope: passScope
                    )
                }
                progress.changeID = outcome.changeID ?? progress.changeID
                progress.changed += outcome.changed
                progress.completed += outcome.completed
            }
            progress.detailed += chunk.count
        }
        // The last fetch can return after a cancel without noticing it; the pass
        // must not then record itself as complete.
        try Task.checkCancellation()
        if !bulk {
            let outcome = try stored {
                try store.applySchemaRelations(
                    profileID: profileID, relations: detailRelations, now: checkedAt, changeID: progress.changeID,
                    scope: passScope
                )
            }
            progress.changeID = outcome.changeID ?? progress.changeID
            progress.relationsAdded = outcome.added
            progress.relationsRemoved = outcome.removed
        }

        // The last read of the catalog, because PostgreSQL refuses every
        // statement after a failed one in the same transaction.
        let views = try await readViewSources(introspector, scope: scope, passScope: passScope, changeID: progress.changeID)

        try stored { try finishChange(progress) }
        // Every addition, removal and new version is stamped with a change
        // row; a first definition is written in place without one, and so
        // are the keys and view sources a reader of the graph sees.
        let changedAnything = progress.changeID != nil || progress.completed > 0 || listing.keysRecorded || views.isChanged
        try stored {
            try store.updateSchemaGraphState(profileID: profileID, scope: passScope) { state in
                Self.markChecked(&state, at: checkedAt)
                // Without the sources the next pass has to look again.
                state.versionToken = views.isRead ? token : nil
                if changedAnything { state.lastChangedAt = checkedAt }
            }
        }
        guard changedAnything else { return .unchanged(checkedAt: checkedAt) }
        return .updated(
            changeID: progress.changeID, added: listing.added, changed: progress.changed,
            removed: listing.removed, completed: progress.completed
        )
    }

    /// Reads which tables each view uses. An account that may not read that
    /// leaves it unknown, also what was known before the right was taken
    /// away. After another failure, such as that of a slow server, what is
    /// stored stays for the views that did not change under `changeID`, and
    /// `isRead` is false. Neither costs the pass what it has read before.
    private func readViewSources(
        _ introspector: any Introspector, scope: SchemaScope, passScope: PassScope, changeID: Int64?
    ) async throws -> (isRead: Bool, isChanged: Bool) {
        let views: [ViewSources]
        do {
            views = try await introspector.viewSources(scope: scope)
        } catch let error as DriverError where error.isRefusal {
            views = []
        } catch {
            try Task.checkCancellation()
            return (false, try stored {
                try store.deleteOutdatedViewSources(profileID: profileID, changeID: changeID, scope: passScope)
            })
        }
        try Task.checkCancellation()
        let sources = views.map { view in
            SchemaViewSources(view: .init(view.view), sources: view.sources.map(SchemaViewSources.Name.init))
        }
        return (true, try stored {
            try store.applySchemaViewSources(profileID: profileID, views: sources, scope: passScope)
        })
    }

    /// The writes for one chunk. A detail is matched to its listed object by
    /// reference, because the introspector omits a table dropped since the
    /// listing; the listed fingerprint is stored with it, so a later pass
    /// skips the object while the fingerprint holds.
    private static func detailWrites(
        for chunk: ArraySlice<SchemaListedObject>, details: [TableDetail]
    ) throws -> [SchemaDetailWrite] {
        let byRef = Dictionary(details.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        return try chunk.compactMap { object in
            guard let detail = byRef[TableRef(database: object.database, name: object.name)] else { return nil }
            let definition = SchemaDefinition(detail: detail)
            // Encoded once: the stored text is the one hashed.
            let json = try definition.json()
            return SchemaDetailWrite(
                database: object.database, name: object.name, kind: object.kind, fingerprint: object.fingerprint,
                definitionHash: ContentHash.fnv1a64(json), definition: json,
                columnText: definition.columnText, indexText: definition.indexText
            )
        }
    }

    /// Puts the column pairs of `pairs`, which a driver lists key by key,
    /// together as keys and gives each key its id: a hash of what it points
    /// at and its pairs in order. A second key with the same pairs, which
    /// every engine accepts, is told apart by its place among them.
    static func listedRelations(_ pairs: [ForeignKeyRelation]) -> [SchemaListedRelation] {
        var keys: [[ForeignKeyRelation]] = []
        for pair in pairs {
            if let last = keys.last?.last, last.isFollowed(by: pair) {
                keys[keys.count - 1].append(pair)
            } else {
                keys.append([pair])
            }
        }
        var seen: [String: Int] = [:]
        return keys.flatMap { key -> [SchemaListedRelation] in
            let first = key[0]
            var parts = [first.target.database ?? "", first.target.name]
            for pair in key { parts += [pair.column, pair.referencedColumn] }
            let hash = ContentHash.fnv1a64(parts.joined(separator: "\u{1F}"))
            let place = [first.source.database ?? "", first.source.name, hash].joined(separator: "\u{1F}")
            let count = seen[place, default: 0] + 1
            seen[place] = count
            return key.enumerated().map { position, pair in
                SchemaListedRelation(
                    srcDatabase: pair.source.database, srcName: pair.source.name, srcColumn: pair.column,
                    dstDatabase: pair.target.database, dstName: pair.target.name, dstColumn: pair.referencedColumn,
                    constraintName: pair.constraintName, keyID: count == 1 ? hash : "\(hash)#\(count)", position: position
                )
            }
        }
    }

    /// The foreign keys of one table as relations. A key without a referenced
    /// schema points into the table's own namespace, which is how an engine
    /// with a single namespace reports it.
    private static func relations(of detail: TableDetail) -> [SchemaListedRelation] {
        detail.foreignKeys.map { key in
            SchemaListedRelation(
                srcDatabase: detail.ref.database, srcName: detail.ref.name, srcColumn: key.column,
                dstDatabase: key.referencedSchema ?? detail.ref.database, dstName: key.referencedTable,
                dstColumn: key.referencedColumn, constraintName: nil
            )
        }
    }

    /// Records why the pass stopped. `lastCheckedAt` stays as it was, so a
    /// reader can tell the schema was not verified again. The state write is
    /// best effort: when the store itself is failing there is nowhere else to
    /// record it, and the outcome still carries the code.
    private func failed(_ error: any Error, progress: PassProgress) -> PassResult {
        let code = Self.code(for: error)
        let failedAt = now()
        // A changed scope says nothing about the database either, and the
        // change already cleared the version token: nothing is recorded, and
        // the coordinator runs the pass again over the new scope unless the
        // pass was cancelled. The scope save deleted the rows outside the new
        // scope, some of them stamped with this pass's change, so the change
        // row counts what is left of it rather than what the pass wrote.
        if (error as? StoreFailure)?.underlying is ScopeChanged {
            if let changeID = progress.changeID {
                try? store.recountSchemaChange(id: changeID, profileID: profileID)
            }
            let outcome: HarvestOutcome = progress.detailed > 0
                ? .partial(detailed: progress.detailed, total: progress.total)
                : .failed(.cancelled)
            return PassResult(outcome: outcome, isFailure: false, prunedAt: nil, scopeChanged: true)
        }
        // The rows the pass did write are stamped with its change row, whose
        // counts must describe them although the pass stopped.
        try? finishChange(progress)
        try? store.updateSchemaGraphState(profileID: profileID) { state in
            // A stored token must describe the stored graph. Once the listing is
            // written the graph has moved past the token, and a catalog token
            // can return to an earlier value, for example when a change is
            // undone, which would stop the next pass before it lists.
            if progress.listing != nil { state.versionToken = nil }
            // Cancelling says nothing about the database: it neither starts nor
            // extends a backoff, and while a backoff runs it leaves the failure
            // that started it on record.
            if code == .cancelled, let retryAfter = state.retryAfter, retryAfter > failedAt { return }
            state.lastErrorCode = code.rawValue
            state.lastErrorAt = failedAt
            if code != .cancelled {
                state.retryAfter = failedAt.addingTimeInterval(Self.backoff(afterFailures: consecutiveFailures + 1))
            }
        }
        let outcome: HarvestOutcome = progress.detailed > 0
            ? .partial(detailed: progress.detailed, total: progress.total)
            : .failed(code)
        return PassResult(outcome: outcome, isFailure: code != .cancelled, prunedAt: nil, failure: code)
    }

    private func finishChange(_ progress: PassProgress) throws {
        guard let changeID = progress.changeID, let listing = progress.listing else { return }
        try store.finishSchemaChange(
            id: changeID, added: listing.added, changed: progress.changed, removed: listing.removed,
            relationsAdded: listing.relationsAdded + progress.relationsAdded,
            relationsRemoved: listing.relationsRemoved + progress.relationsRemoved, finishedAt: now()
        )
    }

    /// The pass's own writes are committed before this runs. A failed prune
    /// only leaves extra history, and returning no time makes the next pass
    /// try again.
    private func prune(at date: Date) -> Date? {
        do {
            try store.pruneSchemaHistory(
                profileID: profileID, olderThan: date.addingTimeInterval(-Self.historyRetention), keepingAtMost: Self.historyCap
            )
            return date
        } catch {
            return nil
        }
    }

    private func stored<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw StoreFailure(underlying: error)
        }
    }

    /// The check only moves forward. Passes of one profile do not overlap
    /// when their coordinators share a gate; should two overlap anyway, the
    /// one that started first and finishes last must not move the check back
    /// and hide a change the feed already listed.
    private static func markChecked(_ state: inout SchemaGraphStateRecord, at date: Date) {
        state.lastCheckedAt = max(state.lastCheckedAt ?? date, date)
        state.lastErrorCode = nil
        state.lastErrorAt = nil
        state.retryAfter = nil
    }

    /// `selectedSchemas` is a JSON array of schema names. A value that does
    /// not decode counts as no selection, the driver's default scope.
    private static func scope(selected: String?) -> SchemaScope {
        guard let selected, let names = try? JSONDecoder().decode([String].self, from: Data(selected.utf8)) else {
            return .allUserSchemas
        }
        return .schemas(names)
    }

    /// One, five, then fifteen minutes: a database that stays down is not
    /// queried on every background trigger, and one that recovers is picked
    /// up within a quarter of an hour.
    static func backoff(afterFailures count: Int) -> TimeInterval {
        switch count {
        case ...1: 60
        case 2: 300
        default: 900
        }
    }

    /// Cancellation wins over whatever error it surfaced as, since a driver
    /// interrupted mid-statement may report the interruption its own way.
    /// Other errors of a driver count as a timeout by their text, because
    /// drivers report network timeouts as ordinary failures, but not one that
    /// has the fields of a server's answer: that one quotes names, such as a
    /// table `session_timeouts`.
    static func code(for error: any Error) -> HarvestErrorCode {
        if error is CancellationError || Task.isCancelled { return .cancelled }
        if (error as? StoreFailure)?.underlying is ScopeChanged { return .cancelled }
        let cause = (error as? ProviderFailure)?.underlying ?? error
        if (cause as? DriverError)?.isRefusal == true { return .permissionDenied }
        switch error {
        case is ProviderFailure:
            return .connectionFailed
        case is StoreFailure:
            return .storeWriteFailed
        case let error as URLError where error.code == .timedOut:
            return .timeout
        case let error as DriverError where error.isStopByServer:
            return .timeout
        case DriverError.queryFailed(_, _, _?):
            return .introspectionFailed
        case is DriverError:
            let text = String(describing: error).lowercased()
            if text.contains("timeout") || text.contains("timed out") { return .timeout }
            switch error {
            case DriverError.connectionLost, DriverError.connectionFailed, DriverError.notConnected: return .connectionFailed
            default: return .introspectionFailed
            }
        default:
            return .introspectionFailed
        }
    }
}

extension SchemaViewSources.Name {
    fileprivate init(_ ref: TableRef) {
        self.init(database: ref.database, name: ref.name)
    }
}

extension ForeignKeyRelation {
    /// Whether `next`, listed right after this pair, is a further column of
    /// the same key.
    fileprivate func isFollowed(by next: ForeignKeyRelation) -> Bool {
        guard source == next.source, target == next.target, constraintName == next.constraintName else { return false }
        guard let position, let following = next.position else { return constraintName != nil }
        return following > position
    }
}
