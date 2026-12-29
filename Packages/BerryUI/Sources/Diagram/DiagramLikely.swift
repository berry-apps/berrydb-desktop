import AppKit
import BerryDiagram
import BerryDriverKit

/// What a person chose about the relationships that no key declares.
struct DiagramLikelyChoice: Sendable, Equatable {
    var isShown = false
    /// The wrong ones, by id. They stay hidden on this diagram.
    var hidden: Set<String> = []
}

struct DiagramLikelyCheck: Sendable, Equatable {
    /// False when the queries of the connection are not logged.
    let usesHistory: Bool
    let hiddenCount: Int
}

/// How many statements of the history have each join. Not for the main thread.
typealias DiagramJoinReader = @Sendable () -> [DiagramJoin: Int]

extension DiagramReading {
    /// With the relationships that are likely where they are asked for.
    /// - Parameter joins: nil without a history.
    /// - Throws: `CancellationError`.
    func checkingLikely(_ joins: [DiagramJoin: Int]?) throws -> DiagramReading {
        var reading = self
        (reading.model.guesses, reading.likely) = ([], nil)
        guard choice.likely.isShown, groups.isEmpty, !model.tables.isEmpty else { return reading }
        let found = try LikelyRelationships.find(in: model, joins: joins ?? [:])
        reading.model.guesses = found.filter { !choice.likely.hidden.contains($0.id) }
        reading.likely = DiagramLikelyCheck(usesHistory: joins != nil, hiddenCount: found.count - reading.model.guesses.count)
        return reading
    }
}

extension DiagramTabState {
    var showsLikely: Bool { reading?.choice.likely.isShown == true }

    func toggleLikely() {
        joins = nil
        changeLikely { $0.isShown.toggle() }
    }

    func hideLikely(_ ids: [String]) { changeLikely { $0.hidden.formUnion(ids) } }

    func showHiddenLikely() { changeLikely { $0.hidden = [] } }

    private func changeLikely(_ change: (inout DiagramLikelyChoice) -> Void) {
        guard canChange, let earlier = drawing, var reading = newest else { return }
        remember()
        change(&reading.choice.likely)
        show(reading, after: earlier) { [self] drawing in
            viewport = viewport.map { drawing.viewport($0, after: earlier) }
            guard let likely = drawing.likely else { return }
            NSAccessibility.announce(DiagramText.likely(drawing.model.guesses.count, likely))
        }
    }

    /// Nil when the task is cancelled.
    func checked(_ reading: DiagramReading) async -> DiagramReading? {
        guard reading.choice.likely.isShown, let read = joinReader() else { return await Self.checked(reading, nil) }
        // One reading for all changes that are made before it ends.
        let task = joins ?? Task.detached { read() }
        joins = task
        return await Self.checked(reading, await task.value)
    }

    private nonisolated static func checked(_ reading: DiagramReading, _ joins: [DiagramJoin: Int]?) async -> DiagramReading? {
        try? reading.checkingLikely(joins)
    }
}

extension DiagramText {
    /// How many statements of the history are read, the newest first.
    static let checkedQueries = 2000

    static func likelyRelationships(_ count: Int, _ bundle: Bundle) -> String {
        count == 1 ? localized("1 likely relationship", bundle) : localized("\(count) likely relationships", bundle)
    }

    /// What was found and what it was found by, also when it is nothing.
    static func likely(_ count: Int, _ check: DiagramLikelyCheck, _ bundle: Bundle = berryModuleBundle) -> String {
        let hidden: String? = switch check.hiddenCount {
        case 0: nil
        case 1: localized("1 is hidden.", bundle)
        default: localized("\(check.hiddenCount) are hidden.", bundle)
        }
        let basis = check.usesHistory
            ? localized("Names, types and the joins in your query history were checked.", bundle)
            : localized("Names and types were checked. Joins were not, because queries of this connection are not logged.", bundle)
        let found: String? = if count > 0 {
            likelyRelationships(count, bundle) + ". " + localized("No foreign key declares them.", bundle)
        } else {
            hidden == nil ? localized("No likely relationships were found.", bundle) : nil
        }
        return [found, hidden, basis].compactMap { $0 }.joined(separator: " ")
    }

    /// Without a full stop, for a list of them.
    static func reasons(_ evidence: DiagramEvidence, for key: DiagramRelationship, in model: DiagramModel, _ bundle: Bundle) -> [String] {
        let parent = name(of: key.constraint.target, in: model)
        let referenced = key.constraint.pairs.first?.referencedColumn
        let column = model.tables.first { $0.id == key.parent }?.columns.first { $0.name == referenced }
        let name = column?.isPrimaryKey == true
            ? localized("Name and type match the primary key of \(parent)", bundle)
            : localized("Name and type match a unique key of \(parent)", bundle)
        let queries: String? = switch evidence.queryCount {
        case 0: nil
        case 1: localized("Joined in 1 of your queries", bundle)
        default: localized("Joined in \(evidence.queryCount) of your queries", bundle)
        }
        return [evidence.matchesName ? name : nil, queries].compactMap { $0 }
    }
}
