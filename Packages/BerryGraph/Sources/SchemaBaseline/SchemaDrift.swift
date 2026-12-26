import BerryDriverKit
import BerryStore
import Foundation

/// What differs between a baseline and the schema of its connection, and how
/// much of it counts. The only place that decides that.
struct SchemaDrift: Sendable {
    let comparison: SchemaComparison
    /// Those that still are what was accepted.
    let accepted: [SchemaBaseline.Accepted]
    /// Of these, the ones whose object could not be looked at now.
    let unseen: [SchemaBaseline.Accepted]
    let counted: Int
    let problem: SchemaBaseline.Problem?
    let seesEverything: Bool

    /// - Parameter sawEverything: whether the account saw everything in an
    ///   earlier check of this baseline.
    init(
        baseline: SchemaSnapshot, current: SchemaSnapshot, ignored: Set<SchemaComparison.Ignorable>,
        accepted: [SchemaBaseline.Accepted], sawEverything: Bool
    ) throws {
        let settings = SchemaComparison.Settings(sourceSchemas: nil, targetSchemas: nil, ignored: ignored, renames: [], declined: [])
        let comparison = try SchemaComparison(source: baseline, target: current, settings: settings)
        self.comparison = comparison
        let sees = current.facts?.seesEverything == true || !current.engine.hidesObjectsWithoutRights
        seesEverything = sees
        let lostRights = sawEverything && !sees

        let marks = Dictionary(accepted.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
        var kept: [SchemaBaseline.Accepted] = []
        var unseen: [SchemaBaseline.Accepted] = []
        var counted = 0
        var hidden = 0
        for entry in comparison.entries {
            let own = marks[entry.id]
            guard entry.isDifference else {
                // What was not read, or is left out for the account, may still
                // be what was accepted.
                let isOpen = entry.outcome == .notCompared && entry.lacksMoreThanSource
                if let own, lostRights || isOpen { unseen.append(own) }
                continue
            }
            if let own, own.mark == Self.mark(of: entry, in: comparison) {
                kept.append(own)
            } else if comparison.mayBeHidden(entry, lostRights: lostRights) || (lostRights && own != nil) {
                hidden += 1
                if let own { unseen.append(own) }
            } else {
                counted += 1
                // It can be what was accepted, once all of it is read again.
                if let own, entry.lacksMoreThanSource { unseen.append(own) }
            }
        }
        problem = Self.problem(in: comparison, lostRights: lostRights, hidden: hidden)
        // Those that are in neither schema now: they are gone, or were not
        // listed.
        if problem != nil || comparison.mayHideTargets {
            let known = Set(comparison.entries.map(\.id))
            unseen += accepted.filter { !known.contains($0.key) }
        }
        self.accepted = kept + unseen
        self.unseen = unseen
        self.counted = counted
    }

    /// Tells one state of a changed object from another. It is of the object
    /// as it was compared, so what is ignored or was not recorded is not in
    /// it.
    ///
    /// It is a hash of what this version of the app reads. Once a later one
    /// reads one more fact, what was accepted before counts again as soon as
    /// the baseline holds that fact too.
    static func mark(of entry: SchemaComparison.Entry, in comparison: SchemaComparison) -> String {
        guard let object = comparison.compared(entry, on: .target), let text = try? SchemaFile.text(of: object) else { return "absent" }
        return ContentHash.fnv1a64(text)
    }

    /// What the baseline itself lacks is told where the differences are
    /// listed. No later check could find it, so it is no reason to say that
    /// this one did not finish.
    private static func problem(in comparison: SchemaComparison, lostRights: Bool, hidden: Int) -> SchemaBaseline.Problem? {
        let schemas = comparison.uncovered.filter { $0.side == .target }.flatMap(\.schemas)
        if !schemas.isEmpty { return .schemas(schemas) }
        if lostRights { return .rights }
        if hidden > 0 { return .hidden(hidden) }
        // One that differs is counted whatever else it hides.
        let open = comparison.entries.filter { $0.outcome == .notCompared && $0.lacksMoreThanSource }.count
        return open > 0 ? .notRead(open) : nil
    }
}

extension SchemaComparison {
    /// Whether a difference can come from the rights of the account alone, so
    /// that it says nothing about the schema: the server leaves out what the
    /// account may not see, without a word.
    ///
    /// - Parameter lostRights: whether the account saw everything before. Then
    ///   parts of an object can be left out too, such as the constraints that
    ///   MariaDB lists only to an account with more than SELECT. For another
    ///   account what is missing in an object it still sees is a change.
    public func mayBeHidden(_ entry: Entry, lostRights: Bool) -> Bool {
        guard mayHideTargets else { return false }
        return entry.outcome == .onlyInSource || (lostRights && entry.onlyLacks)
    }
}

extension SchemaComparison.Entry {
    /// Whether nothing in the target is new or another, and something is
    /// missing.
    fileprivate var onlyLacks: Bool {
        guard outcome == .different, targetName == nil, rules.allSatisfy({ $0.kind == .removed }) else { return false }
        guard let definition else { return !rules.isEmpty }
        let isNewer = !definition.columnsAdded.isEmpty || !definition.columnsChanged.isEmpty || definition.columnsReordered
            || !definition.indexesAdded.isEmpty || !definition.indexesChanged.isEmpty
        return !isNewer
    }

    public var isDifference: Bool {
        switch outcome {
        case .onlyInSource, .onlyInTarget, .different: true
        case .notCompared, .equal: false
        }
    }

    /// Whether something was not read in the target that the source has.
    fileprivate var lacksMoreThanSource: Bool {
        let all = gaps + unrecorded
        let known = Set(all.filter { $0.side == .source }.map { Lack(part: $0.part, fact: $0.fact) })
        let lacksAll = known.contains(Lack(part: nil, fact: nil)) || known.contains(Lack(part: nil, fact: "rules"))
        if lacksAll, target?.definition != nil { return false }
        return all.contains { gap in
            // The history of SQLite never has the type of such a column.
            guard gap.side == .target, gap.fact != "generated_type" else { return false }
            return !known.contains(Lack(part: gap.part, fact: gap.fact)) && !known.contains(Lack(part: nil, fact: gap.fact))
        }
    }

    private struct Lack: Hashable { let part: String?, fact: String? }
}
