import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation

/// The comparison of two schemas, each of a connection now, of a connection
/// at an earlier date or a named point, or of a file: what is chosen, how far
/// the reading is, and what was found. The view model of the workspace keeps
/// it, so a comparison goes on while another tab is in front.
@MainActor @Observable
final class SchemaCompareModel {
    /// One side as it was chosen.
    struct Choice: Equatable, Sendable {
        /// Nil also for a file, which belongs to no connection.
        var profileID: UUID?
        /// Nil for all.
        var schema: String?
        var origin = SchemaSideOrigin.now
    }

    /// One side as it is read, and what it is called in the result.
    struct Side: Equatable, Sendable {
        /// Nil for a file.
        let profile: ConnectionProfile?
        let schema: String?
        /// The name of the connection, with more where another has the same,
        /// or that of the file.
        let label: String
        var origin = SchemaSideOrigin.now
        /// The time whose schema was read, once it was.
        var readAt: Date?

        /// Short, for headings: the database is in `Outcome.fullName`. Two
        /// dates of one connection differ in the date alone, and so can two
        /// named points.
        var name: String {
            let name = schema.map { "\(label) · \($0)" } ?? label
            return switch origin {
            case .now, .file: name
            case let .recorded(date): "\(name) (\(SchemaCompareText.text(readAt ?? date)))"
            case let .point(point): "\(name) (\(SchemaPointText.title(point)))"
            }
        }
        var schemas: [String]? { schema.map { [$0] } }
    }

    enum Phase: Equatable {
        case idle, reading, comparing
        case failed(String)
        case done
    }

    struct Outcome: Sendable {
        let source: Side
        let target: Side
        let snapshots: (source: SchemaSnapshot, target: SchemaSnapshot)
        let comparison: SchemaComparison
        let rows: [Row]
        /// What it was worked out with. The choice in the model can be another
        /// one while the next result is worked out.
        let settings: SchemaComparison.Settings

        func name(_ side: SchemaComparison.Side) -> String { side == .source ? source.name : target.name }
        /// With the database that was read.
        func fullName(_ side: SchemaComparison.Side) -> String {
            let one = side == .source ? source : target
            let snapshot = side == .source ? snapshots.source : snapshots.target
            guard let profile = one.profile else { return one.name }
            return SchemaCompareText.fullName(
                one.label, of: profile, schema: one.schema, kept: one.origin.point?.coverage?.database, current: snapshot.facts?.database
            )
        }
    }

    /// One table or view of the list.
    struct Row: Identifiable, Equatable, Sendable {
        let id: SchemaObjectKey
        let outcome: SchemaComparison.Outcome
        /// Whether something of it was not read, whatever its outcome.
        let hasGaps: Bool
        let targetName: String?
        /// The names of the object and of what differs in it.
        let words: String

        init(_ entry: SchemaComparison.Entry) {
            id = entry.id
            outcome = entry.outcome
            let isUnrecorded = !entry.unrecorded.isEmpty && entry.source != nil && entry.target != nil
            hasGaps = !entry.gaps.isEmpty || isUnrecorded
            targetName = entry.targetName
            var names = [entry.id.qualifiedName, entry.targetName ?? ""]
            names += entry.definition?.columnsAdded ?? []
            names += entry.definition?.columnsRemoved ?? []
            names += (entry.definition?.columnsChanged ?? []).map(\.name)
            names += entry.rules.compactMap(\.name)
            words = names.joined(separator: "\n")
        }
    }

    struct Section: Identifiable, Equatable {
        let outcome: SchemaComparison.Outcome
        let rows: [Row]

        var id: SchemaComparison.Outcome { outcome }
    }

    enum Filter: Hashable, CaseIterable {
        case differences, onlyInSource, onlyInTarget, different, notCompared, equal, all

        func takes(_ row: Row) -> Bool {
            switch self {
            case .differences: [.onlyInSource, .onlyInTarget, .different].contains(row.outcome)
            case .onlyInSource: row.outcome == .onlyInSource
            case .onlyInTarget: row.outcome == .onlyInTarget
            case .different: row.outcome == .different
            case .notCompared: row.hasGaps
            case .equal: row.outcome == .equal
            case .all: true
            }
        }
    }

    enum Kinds: Hashable, CaseIterable { case all, tables, views }

    typealias Report = @Sendable (SchemaComparison.Side, SchemaSnapshotReader.Progress) -> Void
    typealias Read = @MainActor (_ source: Side, _ target: Side, _ report: @escaping Report) async throws
        -> (source: SchemaSnapshot, target: SchemaSnapshot)

    /// Where comparisons to run again are kept.
    struct Storage {
        var load: @MainActor () async throws -> [SavedSchemaComparison] = { [] }
        var save: @MainActor (SavedSchemaComparison) throws -> Void = { _ in }
        var delete: @MainActor (UUID) throws -> Void = { _ in }
    }

    // MARK: Choice

    var source: Choice
    var target: Choice
    private(set) var ignored: Set<SchemaComparison.Ignorable> = []
    private(set) var renames: Set<SchemaComparison.Rename> = []
    private(set) var declined: Set<SchemaComparison.Rename> = []

    // MARK: Saved

    private(set) var saved: [SavedSchemaComparison] = []
    /// The one that is open and keeps what is decided from now on.
    private(set) var openSavedID: UUID?
    /// Why the last saving, loading or deleting did not work.
    private(set) var storageFailure: String?

    // MARK: State

    private(set) var phase: Phase = .idle
    private(set) var progress: [SchemaComparison.Side: SchemaSnapshotReader.Progress] = [:]
    private(set) var outcome: Outcome? { didSet { renewScript() } }
    /// The script for `outcome`, once it was asked for.
    private(set) var script: SchemaScriptModel?
    var showsScript = false { didSet { if showsScript, script == nil { renewScript() } } }
    /// Nil where no script is offered.
    @ObservationIgnored var makeScript: (@MainActor (Outcome) -> SchemaScriptModel?)?

    var search = "" { didSet { if search != oldValue { choose() } } }
    var filter: Filter = .differences { didSet { if filter != oldValue { choose() } } }
    var kinds: Kinds = .all { didSet { if kinds != oldValue { choose() } } }
    /// Whether the filter was set for the person and not by them.
    @ObservationIgnored private var opensOnGaps = false
    var selectedID: SchemaObjectKey?
    /// The rows that pass the search and the filters, by outcome.
    private(set) var sections: [Section] = []

    @ObservationIgnored private let profiles: @MainActor () -> [ConnectionProfile]
    @ObservationIgnored private let storedSchemas: @MainActor (UUID) async -> [String]
    @ObservationIgnored private let read: Read
    @ObservationIgnored private let storage: Storage
    /// Told after a person chose what to ignore.
    @ObservationIgnored private let onIgnoring: @MainActor (SchemaComparison.Ignorable, Bool) -> Void
    /// What else than a server a side can be, and saving one as a file.
    let sources: SchemaSideSources
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The work away from the main actor, which does not end with `task`.
    @ObservationIgnored private(set) var comparing: Task<Result<Outcome, any Error>, Never>?
    /// The sides the answers about renames are for, source first.
    @ObservationIgnored private var comparedSides: [Choice] = []
    /// Tells the answer of the last reading or comparing from an older one.
    @ObservationIgnored private var turn = 0
    /// Those the app has a copy of and those a comparison found.
    private var knownSchemas: [UUID: Set<String>] = [:]

    /// - Parameter storedSchemas: the names of the schemas the app has a copy
    ///   of, to choose from without connecting.
    init(
        source: UUID?, profiles: @escaping @MainActor () -> [ConnectionProfile],
        storedSchemas: @escaping @MainActor (UUID) async -> [String], storage: Storage = Storage(),
        sources: SchemaSideSources = SchemaSideSources(), ignored: Set<SchemaComparison.Ignorable> = [],
        onIgnoring: @escaping @MainActor (SchemaComparison.Ignorable, Bool) -> Void = { _, _ in }, read: @escaping Read
    ) {
        self.source = Choice(profileID: source)
        target = Choice()
        self.profiles = profiles
        self.storedSchemas = storedSchemas
        self.storage = storage
        self.sources = sources
        self.ignored = ignored
        self.onIgnoring = onIgnoring
        self.read = read
    }

    /// The connections whose schema can be compared. With `other` chosen,
    /// those of its engine: the types and texts of two engines differ
    /// everywhere, and a list of that would say nothing.
    func connections(beside other: Choice? = nil) -> [ConnectionProfile] {
        let wanted = other.flatMap { engine(of: $0) }?.family
        return profiles().filter { profile in
            guard let own = profile.driver.flatMap({ SchemaSnapshot.Engine(driver: $0) }) else { return false }
            return wanted == nil || own == wanted
        }
    }

    func profile(_ id: UUID?) -> ConnectionProfile? { profiles().first { $0.id == id } }

    /// What a connection is called in the pickers and in the result.
    func label(of profile: ConnectionProfile) -> String { SchemaCompareText.label(of: profile, among: connections()) }

    /// Which database a side reads, in a sentence. It is the one saved in the
    /// connection, which need not be the one that is open in the workspace.
    func database(of side: SchemaComparison.Side) -> String? {
        let choice = self.choice(side)
        // The connection can have been given another one since.
        if let point = choice.origin.point { return point.coverage?.database.map { L("Database: \($0)") } }
        return profile(choice.profileID).map { SchemaCompareText.database(of: $0, schema: choice.schema) }
    }

    func schemas(of id: UUID?) -> [String] {
        id.flatMap { knownSchemas[$0]?.sorted() } ?? []
    }

    func loadSchemas(of id: UUID?) async {
        guard let id else { return }
        knownSchemas[id, default: []].formUnion(await storedSchemas(id))
    }

    /// Chooses a connection. A schema belongs to its connection, and a target
    /// of another engine cannot stay.
    func choose(_ id: UUID?, for side: SchemaComparison.Side) {
        guard id != choice(side).profileID else { return }
        put(Choice(profileID: id), on: side)
    }

    func choice(_ side: SchemaComparison.Side) -> Choice { side == .source ? source : target }

    func swapSides() {
        (source, target) = (target, source)
        (sources.replaced[.source], sources.replaced[.target]) = (sources.replaced[.target], sources.replaced[.source])
    }

    var isRunning: Bool { phase == .reading || phase == .comparing }

    var canCompare: Bool { side(of: source) != nil && side(of: target) != nil && !isRunning }

    /// Whether both sides read the same tables, as far as the profiles tell.
    var isSameTwice: Bool {
        guard source.origin == target.origin else { return false }
        if case .now = source.origin {
            guard let one = profile(source.profileID), let other = profile(target.profileID), Self.place(one) == Self.place(other) else {
                return false
            }
        } else if source.profileID != target.profileID {
            return false
        }
        guard let first = source.schema, let second = target.schema else { return true }
        return first == second
    }

    private static func place(_ profile: ConnectionProfile) -> [String?] {
        let tunnel = profile.sshEnabled ? profile.sshHost?.lowercased() : nil
        return [profile.driverID, profile.host?.lowercased(), profile.port.map(String.init), profile.database, profile.filePath, tunnel]
    }

    // MARK: Comparing

    func compare() {
        guard canCompare, let source = side(of: self.source), let target = side(of: self.target) else { return }
        if comparedSides != [self.source, self.target] { (renames, declined) = ([], []) }
        comparedSides = [self.source, self.target]
        if let open = saved.first(where: { $0.id == openSavedID }), !isOf(open, source, target) { openSavedID = nil }
        outcome = nil
        if opensOnGaps, filter == .notCompared { filter = .differences }
        opensOnGaps = false
        sections = []
        selectedID = nil
        // Before anything is opened. A saved comparison can name connections
        // that were changed since.
        if let first = engine(of: self.source), let second = engine(of: self.target), first.family != second.family {
            let refusal = SchemaComparison.Failure.differentEngines(first, second)
            phase = .failed(SchemaCompareText.failure(refusal, source.name, target.name))
            return
        }
        self.turn += 1
        let turn = self.turn
        phase = .reading
        progress = [:]
        let report: Report = { [weak self] side, step in
            Task { @MainActor [weak self] in self?.note(step, of: side, in: turn) }
        }
        task = Task { [read] in
            do {
                let snapshots = try await read(source, target, report)
                guard turn == self.turn else { return }
                for (side, snapshot) in [(source, snapshots.source), (target, snapshots.target)] {
                    if let id = side.profile?.id { knownSchemas[id, default: []].formUnion(snapshot.schemas) }
                }
                await work(out: snapshots, source, target)
            } catch {
                guard turn == self.turn else { return }
                phase = error is CancellationError ? .idle : .failed(SchemaCompareText.failure(error, source.name, target.name))
            }
        }
    }

    /// Steps reach the main actor in tasks of their own, which can overtake
    /// each other.
    private func note(_ step: SchemaSnapshotReader.Progress, of side: SchemaComparison.Side, in turn: Int) {
        guard turn == self.turn, phase == .reading, step.done >= progress[side]?.done ?? 0 else { return }
        progress[side] = step
    }

    private func renewScript() {
        script?.stop()
        script = showsScript && offersScript ? outcome.flatMap { makeScript?($0) } : nil
    }

    /// Whether there is something to write, and a server to write it for.
    var offersScript: Bool {
        guard makeScript != nil, let outcome, outcome.writableTarget != nil else { return false }
        return outcome.comparison.differences > 0
    }

    /// Ends what still reads, when nobody looks at the comparison any more.
    func close() {
        cancel()
        script?.stop()
    }

    /// Stops at once, whether or not a server stops too.
    func cancel() {
        turn += 1
        task?.cancel()
        task = nil
        comparing?.cancel()
        guard isRunning else { return }
        phase = outcome == nil ? .idle : .done
        // The result that stays was made with these.
        guard let settings = outcome?.settings else { return }
        (ignored, renames, declined) = (settings.ignored, settings.renames, settings.declined)
        keepDecisions()
    }

    private var settings: SchemaComparison.Settings {
        .init(sourceSchemas: nil, targetSchemas: nil, ignored: ignored, renames: renames, declined: declined)
    }

    private func work(out snapshots: (source: SchemaSnapshot, target: SchemaSnapshot), _ source: Side, _ target: Side) async {
        self.turn += 1
        let turn = self.turn
        var settings = self.settings
        settings.sourceSchemas = source.schemas
        settings.targetSchemas = target.schemas
        phase = .comparing
        let chosen = settings
        let (one, other) = (source.read(at: snapshots.source.readAt), target.read(at: snapshots.target.readAt))
        // Of several quick changes only the last one is worked out to its end.
        self.comparing?.cancel()
        let running = Task.detached(priority: .userInitiated) { () -> Result<Outcome, any Error> in
            Result {
                let comparison = try SchemaComparison(source: snapshots.source, target: snapshots.target, settings: chosen)
                return Outcome(
                    source: one, target: other, snapshots: snapshots, comparison: comparison,
                    rows: comparison.entries.map(Row.init), settings: chosen
                )
            }
        }
        self.comparing = running
        let result = await running.value
        guard turn == self.turn else { return }
        self.comparing = nil
        switch result {
        case let .success(found):
            let isNew = outcome == nil
            outcome = found
            phase = .done
            if isNew, filter == .differences, found.comparison.differences == 0, found.rows.contains(where: \.hasGaps) {
                opensOnGaps = true
                filter = .notCompared
            }
            choose()
        case let .failure(error):
            phase = .failed(SchemaCompareText.failure(error, source.name, target.name))
        }
    }

    /// Works the result out again from what was read, without a server.
    private func workOutAgain() {
        guard let outcome, !isRunning || phase == .comparing else { return }
        task?.cancel()
        // At once, so that `cancel()` finds something to stop.
        phase = .comparing
        task = Task {
            guard !Task.isCancelled else { return }
            await work(out: outcome.snapshots, outcome.source, outcome.target)
        }
    }

    func setIgnored(_ difference: SchemaComparison.Ignorable, _ isIgnored: Bool) {
        if isIgnored { ignored.insert(difference) } else { ignored.remove(difference) }
        keepDecisions()
        onIgnoring(difference, isIgnored)
        workOutAgain()
    }

    /// Takes what was chosen elsewhere, for the comparison that is made next.
    func take(ignored differences: Set<SchemaComparison.Ignorable>) { ignored = differences }

    func answer(_ rename: SchemaComparison.Rename, isRename: Bool) {
        if isRename { renames.insert(rename) } else { declined.insert(rename) }
        keepDecisions()
        workOutAgain()
    }

    /// Takes back that something was renamed, and with a table what was said
    /// about its columns.
    func undo(_ rename: SchemaComparison.Rename) {
        renames = renames.filter { other in
            let isColumnOfIt = rename.column == nil && other.table == rename.table && other.schema == rename.schema
            return other != rename && !isColumnOfIt
        }
        keepDecisions()
        workOutAgain()
    }

    func confirmedRenames(of entry: SchemaComparison.Entry) -> [SchemaComparison.Rename] {
        let own = renames.filter { $0.table == entry.id.name && $0.schema == entry.id.database }
        return own.sorted { ($0.column ?? "") < ($1.column ?? "") }
    }

    // MARK: Running again

    func loadSaved() async {
        do {
            saved = try await storage.load()
        } catch {
            storageFailure = error.localizedDescription
        }
    }

    /// Saves what is chosen now under a name, and keeps later decisions there.
    func save(as name: String) {
        guard let one = source.profileID, let other = target.profileID, !hasPoint else { return }
        var settings = self.settings
        settings.sourceSchemas = source.schema.map { [$0] }
        settings.targetSchemas = target.schema.map { [$0] }
        (settings.sourceRecordedAt, settings.targetRecordedAt) = (source.origin.date, target.origin.date)
        if comparedSides != [source, target] { (settings.renames, settings.declined) = ([], []) }
        store(SavedSchemaComparison(name: name, sourceProfileID: one, targetProfileID: other, settingsJSON: ""), settings)
    }

    /// Takes the choice and the decisions of a saved comparison and runs it.
    func open(_ comparison: SavedSchemaComparison) {
        guard !isRunning else { return }
        guard let settings = Self.settings(of: comparison) else {
            storageFailure = L("“\(comparison.name)” was saved by another version of BerryDB and cannot be read.")
            return
        }
        func choice(_ id: UUID, _ schemas: [String]?, _ date: Date?) -> Choice {
            Choice(profileID: id, schema: schemas?.first, origin: date.map { .recorded(at: $0) } ?? .now)
        }
        source = choice(comparison.sourceProfileID, settings.sourceSchemas, settings.sourceRecordedAt)
        target = choice(comparison.targetProfileID, settings.targetSchemas, settings.targetRecordedAt)
        (ignored, renames, declined) = (settings.ignored, settings.renames, settings.declined)
        comparedSides = [source, target]
        openSavedID = comparison.id
        compare()
    }

    func delete(_ comparison: SavedSchemaComparison) {
        do {
            try storage.delete(comparison.id)
            saved.removeAll { $0.id == comparison.id }
            if openSavedID == comparison.id { openSavedID = nil }
            storageFailure = nil
        } catch {
            storageFailure = error.localizedDescription
        }
    }

    private func keepDecisions() {
        guard let open = saved.first(where: { $0.id == openSavedID }), var settings = Self.settings(of: open) else { return }
        (settings.ignored, settings.renames, settings.declined) = (ignored, renames, declined)
        store(open, settings)
    }

    private func store(_ comparison: SavedSchemaComparison, _ settings: SchemaComparison.Settings) {
        do {
            var comparison = comparison
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            comparison.settingsJSON = String(decoding: try encoder.encode(settings), as: UTF8.self)
            comparison.updatedAt = Date()
            try storage.save(comparison)
            saved.removeAll { $0.id == comparison.id }
            saved.append(comparison)
            saved.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            openSavedID = comparison.id
            storageFailure = nil
        } catch {
            storageFailure = error.localizedDescription
        }
    }

    private static func settings(of comparison: SavedSchemaComparison) -> SchemaComparison.Settings? {
        try? JSONDecoder().decode(SchemaComparison.Settings.self, from: Data(comparison.settingsJSON.utf8))
    }

    private func isOf(_ comparison: SavedSchemaComparison, _ source: Side, _ target: Side) -> Bool {
        guard comparison.sourceProfileID == source.profile?.id, comparison.targetProfileID == target.profile?.id else {
            return false
        }
        guard source.origin.point == nil, target.origin.point == nil else { return false }
        let settings = Self.settings(of: comparison)
        guard settings?.sourceRecordedAt == source.origin.date, settings?.targetRecordedAt == target.origin.date else { return false }
        return settings?.sourceSchemas == source.schemas && settings?.targetSchemas == target.schemas
    }

    // MARK: The list

    private func choose() {
        guard let outcome else {
            sections = []
            return
        }
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = outcome.rows.filter { row in
            guard filter.takes(row) else { return false }
            if kinds != .all, (row.id.kind == "view") != (kinds == .views) { return false }
            return text.isEmpty || row.words.localizedCaseInsensitiveContains(text)
        }
        let grouped = Dictionary(grouping: rows, by: \.outcome)
        sections = SchemaComparison.Outcome.allCases.compactMap { outcome in
            grouped[outcome].map { Section(outcome: outcome, rows: $0) }
        }
        let isShown = rows.contains { $0.id == selectedID }
        if !isShown { selectedID = sections.first?.rows.first?.id }
    }

    var selected: SchemaComparison.Entry? {
        guard let selectedID else { return nil }
        return outcome?.comparison.entries.first { $0.id == selectedID }
    }
}
