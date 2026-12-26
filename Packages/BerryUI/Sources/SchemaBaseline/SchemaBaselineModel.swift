import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The baseline of one connection: what is pinned, how the last check ended,
/// and the comparison that lists the differences. The view model of the
/// workspace keeps it while its tab is open.
@MainActor @Observable
final class SchemaBaselineModel {
    /// What can be pinned.
    enum Origin: Equatable, Sendable {
        case now
        case recorded(at: Date)
        case file(SchemaSideFile)
        case connection(UUID)
    }

    /// Why the connection is checked only when somebody asks for it.
    enum Manual: Equatable, Sendable, CaseIterable {
        case production, noLicence
        /// Those that have no baseline either. The one of a connection is
        /// of its own database, not of another one in a window.
        case unsaved, notCovered, otherDatabase
    }

    enum Phase: Equatable {
        case idle, pinning, checking
        case failed(String)
    }

    /// What pinning or checking gave.
    struct Answer: Sendable {
        let baseline: SchemaBaseline?
        /// The schema as it was read for it, on a connection whose schema is
        /// not recorded.
        var read: SchemaSnapshot?
    }

    /// The work of the workspace.
    struct Work {
        var manual: @MainActor () -> Manual? = { nil }
        /// Moves when the recorded schema does.
        var version: @MainActor () -> [Int] = { [] }
        /// Throws when there is one that cannot be read.
        var load: @MainActor () async throws -> SchemaBaseline? = { nil }
        var copy: @MainActor (SchemaBaseline) async throws -> SchemaSideFile = { _ in throw CancellationError() }
        var recorded: @MainActor (SchemaSnapshot.Engine) async throws -> SchemaSnapshot = { _ in throw CancellationError() }
        var pin: @MainActor (Origin) async throws -> Answer = { _ in throw CancellationError() }
        var check: @MainActor () async throws -> Answer = { throw CancellationError() }
        /// The decision is worked out away from the main actor.
        var decide: @MainActor (
            SchemaBaseline, _ decision: @escaping @Sendable () -> SchemaBaselines.Decision, _ shown: SchemaSnapshot
        ) async throws -> SchemaBaseline? = { _, _, _ in nil }
        var remove: @MainActor () async throws -> Void = {}
        var span: @MainActor () async -> RecordedSchemaSpan? = { nil }
        /// The other connections of the same engine.
        var others: @MainActor () -> [ConnectionProfile] = { [] }
    }

    /// What the listed differences were worked out from.
    private struct Listed: Equatable {
        let id: UUID
        let version: [Int]
        let readings: Int?
        /// A right that came or went moves no revision of the schema.
        let seesEverything: Bool?
    }

    /// A schema that was read here, and the check that compared it.
    private struct Read {
        let schema: SchemaSnapshot
        let id: UUID
        let readings: Int

        func isLast(of baseline: SchemaBaseline) -> Bool { id == baseline.id && readings == baseline.readings }
    }

    /// Nil for a connection that is not saved.
    let profile: ConnectionProfile?
    private(set) var baseline: SchemaBaseline? = nil {
        didSet {
            let all = baseline?.accepted ?? []
            acceptedKeys = Set(all.filter { $0.isUnseen != true }.map(\.key))
            unseenKeys = Set(all.filter { $0.isUnseen == true }.map(\.key))
        }
    }
    private var acceptedKeys: Set<SchemaObjectKey> = []
    /// Those that were accepted and that the last check could not see whole.
    private var unseenKeys: Set<SchemaObjectKey> = []
    /// Whether there is a baseline that this version of the app cannot read.
    private(set) var isUnreadable = false
    /// Whether the store was asked for one.
    private(set) var isLoaded = false
    private(set) var phase = Phase.idle
    /// Why the store did not give the baseline. What was shown before stays.
    private var loadFailure: String?
    /// Why the last answer about a difference was not kept.
    private(set) var decisionFailure: String?
    /// The differences, or nil while there is nothing to list them from.
    private(set) var compare: SchemaCompareModel?
    private(set) var span: RecordedSchemaSpan?

    @ObservationIgnored private let work: Work
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The answers about differences, one after another.
    @ObservationIgnored private var deciding: Task<Void, Never>?
    @ObservationIgnored private var openDecisions = 0
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var listed: Listed?
    /// The schema that was read last, on a connection whose schema is not
    /// recorded. It is kept in memory alone.
    @ObservationIgnored private var read: Read?
    @ObservationIgnored private var isClosed = false

    init(profile: ConnectionProfile?, work: Work) {
        self.profile = profile
        self.work = work
    }

    var manual: Manual? { work.manual() }
    /// Whether the connection can have a baseline at all.
    var canPin: Bool { profile != nil && manual != .unsaved && manual != .notCovered && manual != .otherDatabase }
    var isBusy: Bool { phase == .pinning || phase == .checking }
    /// What did not work, in the words of the screen.
    var failure: String? {
        if case let .failed(reason) = phase { return reason }
        return loadFailure
    }
    var others: [ConnectionProfile] { work.others() }

    /// Reads what is stored, and lists the differences again when either side
    /// is another one.
    func refresh() async {
        guard canPin else {
            isLoaded = true
            return
        }
        await load()
        isLoaded = true
        await list()
    }

    private func load() async {
        do {
            baseline = try await work.load()
            (isUnreadable, loadFailure) = (false, nil)
        } catch SchemaBaselines.Refusal.unreadable {
            (baseline, isUnreadable, loadFailure) = (nil, true, nil)
        } catch {
            loadFailure = error is CancellationError ? nil : SchemaBaselineText.failure(error)
        }
    }

    /// Takes what was written, unless a later check was loaded since.
    private func take(_ found: SchemaBaseline?) {
        if let found, let baseline, baseline.isNewer(than: found) { return }
        baseline = found
    }

    func loadSpan() async { span = await work.span() }

    // MARK: Pinning and checking

    func pin(_ origin: Origin) {
        run(.pinning) { [work] in try await work.pin(origin) }
    }

    func checkNow() {
        run(.checking) { [work] in try await work.check() }
    }

    private func run(_ phase: Phase, _ body: @escaping @MainActor () async throws -> Answer) {
        guard canPin, !isBusy else { return }
        self.turn += 1
        let turn = self.turn
        self.phase = phase
        decisionFailure = nil
        task = Task {
            do {
                let answer = try await body()
                guard turn == self.turn else { return await loadAfterStop() }
                take(answer.baseline)
                loadFailure = nil
                if let schema = answer.read, let found = answer.baseline {
                    read = Read(schema: schema, id: found.id, readings: found.readings)
                }
                self.phase = .idle
                await list()
            } catch {
                guard turn == self.turn else { return await loadAfterStop() }
                self.phase = error is CancellationError ? .idle : .failed(SchemaBaselineText.failure(error))
                // A check that failed is noted beside the baseline, and
                // another window can have changed it.
                await load()
                await list()
            }
        }
    }

    /// What was stopped can have written the baseline just before.
    private func loadAfterStop() async {
        if !isClosed, !isBusy { await refresh() }
    }

    /// Stops a reading. What was pinned before stays.
    func cancel() {
        turn += 1
        task?.cancel()
        task = nil
        if isBusy { phase = .idle }
    }

    func close() {
        isClosed = true
        cancel()
        compare?.cancel()
    }

    func remove() async {
        do {
            try await work.remove()
            (baseline, isUnreadable, loadFailure) = (nil, false, nil)
            read = nil
            listed = nil
            compare?.cancel()
            compare = nil
            phase = .idle
        } catch {
            phase = .failed(SchemaBaselineText.failure(error))
        }
    }

    // MARK: The differences

    private func list() async {
        guard let baseline, let profile else {
            compare?.cancel()
            (compare, listed) = (nil, nil)
            return
        }
        let isManual = manual != nil
        // Without a recorded schema there is only what was read here, until
        // another window reads it again.
        guard !isManual || read?.isLast(of: baseline) == true else {
            compare?.cancel()
            (compare, listed) = (nil, nil)
            return
        }
        let wanted = Listed(
            id: baseline.id, version: isManual ? [] : work.version(), readings: isManual ? read?.readings : nil,
            seesEverything: baseline.check?.seesEverything
        )
        // Another window can have chosen what is ignored. An answer of this
        // one is not stored yet while it is being decided.
        let isIgnoringOther = openDecisions == 0 && compare.map { $0.ignored != baseline.ignored } == true
        guard wanted != listed || isIgnoringOther else { return }
        let isSame = listed?.id == baseline.id
        listed = wanted
        if !isSame || compare == nil {
            do {
                let copy = try await work.copy(baseline)
                guard listed == wanted else { return }
                compare?.cancel()
                compare = comparison(of: copy, with: profile, baseline)
            } catch {
                guard listed == wanted else { return }
                listed = nil
                phase = .failed(SchemaBaselineText.failure(error))
                return
            }
        }
        let origin: SchemaSideOrigin = isManual ? .now : .recorded(at: baseline.check?.at ?? baseline.takenAt)
        compare?.cancel()
        if openDecisions == 0 { compare?.take(ignored: baseline.ignored) }
        compare?.target = SchemaCompareModel.Choice(profileID: profile.id, origin: origin)
        compare?.compare()
    }

    private func comparison(of copy: SchemaSideFile, with profile: ConnectionProfile, _ baseline: SchemaBaseline) -> SchemaCompareModel {
        let pinned = SchemaBaselines.side(copy.snapshot)
        let known = [profile]
        let model = SchemaCompareModel(
            source: nil, profiles: { known }, storedSchemas: { _ in [] }, ignored: baseline.ignored,
            onIgnoring: { [weak self] in self?.ignore($0, $1) },
            read: { [weak self] _, _, _ in
                guard let self else { throw CancellationError() }
                if self.manual != nil, let read = self.read { return (source: pinned, target: read.schema) }
                return (source: pinned, target: try await self.work.recorded(pinned.engine))
            }
        )
        model.source = SchemaCompareModel.Choice(origin: .file(copy: copy))
        return model
    }

    // MARK: Deciding

    /// Whether the difference of this table or view was accepted, and it was
    /// not changed since.
    func isAccepted(_ key: SchemaObjectKey) -> Bool { acceptedKeys.contains(key) }

    /// Whether it was accepted, and only a part of it can be seen by now.
    func isUnseen(_ key: SchemaObjectKey) -> Bool { unseenKeys.contains(key) }

    /// Those of them that are not in the list of differences, where each has its
    /// answer beside it. Nothing until there is a list.
    var unseenElsewhere: [SchemaObjectKey] {
        guard !unseenKeys.isEmpty, let entries = compare?.outcome?.comparison.entries else { return [] }
        let listed = Set(entries.filter(\.isDifference).map(\.id))
        return unseenKeys.subtracting(listed).sorted { $0.qualifiedName < $1.qualifiedName }
    }

    /// Whether the account may just not see it, so that it is listed and not
    /// counted.
    func mayBeHidden(_ entry: SchemaComparison.Entry) -> Bool {
        if isUnseen(entry.id) { return true }
        // Of an account that sees everything the comparison hides nothing.
        let lostRights = baseline?.check?.sawEverything == true
        return compare?.outcome?.comparison.mayBeHidden(entry, lostRights: lostRights) == true
    }

    private func isOpen(_ entry: SchemaComparison.Entry) -> Bool {
        entry.isDifference && !isAccepted(entry.id) && !mayBeHidden(entry)
    }

    /// Those that are listed and count.
    var open: [SchemaComparison.Entry] { (compare?.outcome?.comparison.entries ?? []).filter { isOpen($0) } }

    /// The same as asking `open`, at the cost of the first one.
    var hasOpen: Bool { compare?.outcome?.comparison.entries.contains { isOpen($0) } == true }

    func accept(_ entries: [SchemaComparison.Entry]) {
        guard let comparison = compare?.outcome?.comparison else { return }
        let chosen = entries.filter(\.isDifference)
        decide(accepting: chosen.map(\.id)) { .accept(chosen.map { SchemaBaselines.accepted($0, in: comparison) }) }
    }

    func countAgain(_ keys: [SchemaObjectKey]) { decide { .countAgain(keys) } }

    private func ignore(_ difference: SchemaComparison.Ignorable, _ isIgnored: Bool) {
        decide { isIgnored ? .ignore([difference]) : .ignore([], again: [difference]) }
    }

    private func decide(accepting keys: [SchemaObjectKey] = [], _ decision: @escaping @Sendable () -> SchemaBaselines.Decision) {
        guard let baseline, let shown = compare?.outcome?.snapshots.target else { return }
        let earlier = deciding
        openDecisions += 1
        deciding = Task {
            await earlier?.value
            do {
                let found = try await work.decide(baseline, decision, shown)
                openDecisions -= 1
                guard self.baseline?.id == baseline.id else { return }
                take(found)
                let taken = Set((found?.accepted ?? []).map(\.key))
                let refused = keys.filter { !taken.contains($0) }.count
                decisionFailure = refused == 0 ? nil : SchemaBaselineText.changed(refused)
                // They are another object by now, or are compared otherwise.
                if refused > 0, openDecisions == 0 { listed = nil }
                await list()
            } catch {
                openDecisions -= 1
                // Another window can have replaced or checked it.
                await refresh()
                decisionFailure = SchemaBaselineText.failure(error)
            }
        }
    }
}
