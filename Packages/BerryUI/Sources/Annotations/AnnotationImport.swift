import BerryGraph
import BerryStore
import Foundation
import Observation

/// The sheets about names and about the comments of the database, one at a
/// time.
enum AnnotationSheet: Identifiable {
    case importing(AnnotationImport)
    case placing(AnnotationPlacing)
    /// The field, with the review of its statement over it.
    case comment(CommentDraft)
    /// A review of comments that no field was opened for.
    case reviewing(ReviewChangesSheetModel)

    var id: ObjectIdentifier {
        switch self {
        case .importing(let model): ObjectIdentifier(model)
        case .placing(let model): ObjectIdentifier(model)
        case .comment(let draft): ObjectIdentifier(draft)
        case .reviewing(let model): ObjectIdentifier(model)
        }
    }
}

/// What names were looked up in.
enum AnnotationBasis: Equatable, Sendable {
    /// The schema that was read on this date, with its columns. `besides` are
    /// the tables of names that it cannot tell of, such as a partition.
    case recorded(Date, besides: [String] = [])
    /// The tables that the window lists. The date is that of columns which
    /// were recorded and cannot be relied on.
    case tables(recorded: Date?)

    /// Whether every name was looked up, with its column.
    var isComplete: Bool {
        if case .recorded(_, let missing) = self { missing.isEmpty } else { false }
    }

    /// The same for `texts`, which were looked up in `snapshot`. Without those
    /// of a kind that a later version added: their table was compared all the
    /// same.
    func looking(for texts: [SchemaAnnotation], in snapshot: SchemaSnapshot) -> AnnotationBasis {
        guard case .recorded(let date, _) = self else { return self }
        let unknown = snapshot.placing(texts.filter(\.place.isOfKnownKind)).unknown
        return .recorded(date, besides: Set(unknown.map(\.place.object.qualifiedName)).sorted())
    }
}

/// Takes over the names of a file or of another database. Nothing is saved
/// before the person has seen what would change.
@MainActor @Observable
final class AnnotationImport {
    enum Phase: Equatable {
        case reading, review, saving
        case done(Outcome)
        case failed(String)
    }

    /// What became of the texts, each counted once.
    struct Outcome: Equatable, Sendable {
        var added = 0
        var updated = 0
        /// Here already.
        var unchanged = 0
        /// Conflicts that were decided for the other text, and for the one
        /// that was here.
        var taken = 0
        var kept = 0
    }

    struct Work {
        /// Called once: a file that changes meanwhile changes nothing.
        var read: @MainActor () async throws -> AnnotationFile.Contents = { throw CancellationError() }
        /// Compares with what is here now. `basis` is nil where nothing was
        /// looked up.
        var merge: @MainActor (AnnotationFile.Contents) async throws -> (merge: AnnotationMerge, basis: AnnotationBasis?) = { _ in
            throw CancellationError()
        }
        /// Returns how many texts were saved.
        var apply: @MainActor (AnnotationMerge) async throws -> Int = { _ in 0 }
    }

    /// The file or the database, in words that follow "from".
    let source: String
    /// The words before a text that comes from there.
    let otherSide: String
    /// The connection, with its database where it can have several.
    let destination: String
    /// What has no table afterwards.
    let placing: AnnotationPlacing
    private(set) var phase = Phase.reading
    private(set) var merge: AnnotationMerge?
    private(set) var basis: AnnotationBasis?
    /// How many texts were saved before another window changed the rest.
    private(set) var savedBefore: Int?
    /// Why the last step failed. What was decided stays, to try it again.
    private(set) var problem: String?

    @ObservationIgnored let work: Work
    @ObservationIgnored var onImported: @MainActor () -> Void = {}
    @ObservationIgnored private(set) var saving: Task<Void, Never>?
    @ObservationIgnored private var contents: AnnotationFile.Contents?
    @ObservationIgnored private var outcome = Outcome()

    init(source: String, otherSide: String, destination: String, work: Work, placing: AnnotationPlacing) {
        self.source = source
        self.otherSide = otherSide
        self.destination = destination
        self.work = work
        self.placing = placing
    }

    func load() async {
        guard merge == nil, await compare() else { return }
        outcome.unchanged = merge?.unchanged ?? 0
    }

    /// Whether `merge` is of now.
    private func compare() async -> Bool {
        phase = .reading
        do {
            let file: AnnotationFile.Contents
            if let contents { file = contents } else { file = try await work.read() }
            contents = file
            let found = try await work.merge(file)
            merge = found.merge
            basis = found.basis
            phase = .review
            return true
        } catch {
            guard !(error is CancellationError) else { return false }
            fail(AnnotationScreenText.failure(error))
            return false
        }
    }

    /// An older comparison can still be saved: what changed since then is left
    /// as it is.
    private func fail(_ reason: String) {
        guard merge != nil else { return phase = .failed(reason) }
        problem = reason
        phase = .review
    }

    // MARK: Conflicts

    func choose(theirs: Bool, for id: AnnotationMerge.Conflict.ID) {
        guard let place = merge?.conflicts.firstIndex(where: { $0.id == id }) else { return }
        merge?.conflicts[place].takesTheirs = theirs
    }

    func chooseAll(theirs: Bool) {
        guard let count = merge?.conflicts.count else { return }
        for place in 0..<count { merge?.conflicts[place].takesTheirs = theirs }
    }

    // MARK: Saving

    var canSave: Bool { phase == .review && (merge?.saves ?? 0) > 0 }

    func save() {
        guard canSave, let merge else { return }
        phase = .saving
        problem = nil
        saving = Task {
            do {
                let saved = try await work.apply(merge)
                guard saved >= merge.saves else {
                    // Another window changed some of them meanwhile, so they
                    // are looked at again.
                    savedBefore = (savedBefore ?? 0) + saved
                    if await compare(), let rest = self.merge { count(merge, besides: rest) }
                    return
                }
                count(merge)
                outcome.kept = merge.conflicts.count(where: { !$0.takesTheirs })
                await placing.load()
                phase = .done(outcome)
                onImported()
            } catch {
                fail(AnnotationScreenText.failure(error))
            }
        }
    }

    /// Counts what was saved of `merge`: all that is not in `rest`, which was
    /// compared afterwards.
    private func count(_ merge: AnnotationMerge, besides rest: AnnotationMerge? = nil) {
        func id(_ text: SchemaAnnotation) -> AnnotationMerge.Conflict.ID { .init(place: text.place, field: text.field) }
        var left: Set<AnnotationMerge.Conflict.ID> = []
        if let rest {
            left.formUnion((rest.added + rest.updated).map(id))
            left.formUnion(rest.conflicts.map(\.id))
        }
        outcome.added += merge.added.count(where: { !left.contains(id($0)) })
        outcome.updated += merge.updated.count(where: { !left.contains(id($0)) })
        outcome.taken += merge.conflicts.count(where: { $0.takesTheirs && !left.contains($0.id) })
    }
}

/// Names whose table or column is not in the database, and where they may
/// belong. A place is only proposed: a wrong guess would put a description on
/// the wrong table.
@MainActor @Observable
final class AnnotationPlacing {
    typealias Place = SchemaAnnotation.Place

    struct Row: Identifiable, Sendable {
        /// A table that is gone is one place, with all its columns.
        let place: Place
        /// Another database of the connection, for which they were written.
        let database: String?
        let texts: [SchemaAnnotation]
        /// Where they would go. It starts with the proposed place.
        var target: Place?
        private let proposed: Place?
        private let reason: String?

        struct ID: Hashable, Sendable {
            let database: String?
            let place: Place
        }

        var id: ID { ID(database: database, place: place) }

        init(place: Place, in database: String? = nil, texts: [SchemaAnnotation], target: Place? = nil, because reason: String? = nil) {
            self.place = place
            self.database = database
            self.texts = texts
            self.target = target
            proposed = target
            self.reason = reason
        }

        /// Why the target is proposed. Nil without one, and for one that the
        /// person chose.
        var whyProposed: String? { target != nil && target == proposed ? reason : nil }
    }

    struct Found: Sendable {
        let rows: [Row]
        /// Nil where nothing was looked up.
        let basis: AnnotationBasis?
        /// Texts at places of a kind that a later version added. They cannot
        /// be looked up, and are in none of the rows.
        var ofLaterKinds = 0
    }

    enum Phase: Equatable {
        case reading, shown
        /// The tables of the database are not known, so nothing can be said.
        case notChecked
        case failed(String)
    }

    struct Work {
        /// Nil when it is not known which tables there are.
        var find: @MainActor () async throws -> Found? = { nil }
        /// The places that the texts of one could belong to.
        var choices: @MainActor (Row) async throws -> [Place] = { _ in [] }
        /// Returns how many texts stay because their new place has one.
        var move: @MainActor (Row, Place) async throws -> Int = { _, _ in 0 }
        /// Returns how many were changed meanwhile, and stay.
        var delete: @MainActor (Row) async throws -> Int = { _ in 0 }
    }

    private(set) var phase = Phase.reading
    private(set) var rows: [Row] = []
    private(set) var basis: AnnotationBasis?
    private(set) var ofLaterKinds = 0
    /// What the last step left.
    private(set) var note: String?
    private(set) var isWorking = false

    @ObservationIgnored let work: Work
    @ObservationIgnored private(set) var working: Task<Void, Never>?

    init(work: Work) { self.work = work }

    func load() async {
        do {
            guard let found = try await work.find() else {
                (rows, phase) = ([], .notChecked)
                return
            }
            // What the person chose for the others stays.
            let chosen = Dictionary(rows.map { ($0.id, $0.target) }) { first, _ in first }
            rows = found.rows.map { row in
                var row = row
                if let target = chosen[row.id].flatMap({ $0 }) { row.target = target }
                return row
            }
            (basis, ofLaterKinds) = (found.basis, found.ofLaterKinds)
            phase = .shown
        } catch {
            guard !(error is CancellationError) else { return }
            phase = .failed(AnnotationScreenText.failure(error))
        }
    }

    func choose(_ target: Place, for row: Row) {
        guard let place = rows.firstIndex(where: { $0.id == row.id }) else { return }
        rows[place].target = target
    }

    func move(_ row: Row) {
        guard let target = row.target else { return }
        run {
            let staying = try await self.work.move(row, target)
            return staying > 0 ? L("Texts that stay, because their new place has one already: \(staying)") : nil
        }
    }

    func delete(_ row: Row) {
        run {
            let staying = try await self.work.delete(row)
            return staying > 0 ? AnnotationScreenText.changedMeanwhile(staying) : nil
        }
    }

    private func run(_ step: @escaping @MainActor () async throws -> String?) {
        guard !isWorking else { return }
        isWorking = true
        working = Task {
            defer { isWorking = false }
            do {
                note = try await step()
            } catch {
                note = AnnotationScreenText.failure(error)
            }
            await load()
        }
    }
}
