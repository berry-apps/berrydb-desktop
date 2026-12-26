import BerryDriverKit
import BerryStore
import Foundation

/// What differs between a baseline and the schema of its connection, and how
/// much of it counts. The only place that decides that.
struct SchemaDrift: Sendable {
    let comparison: SchemaComparison
    /// Those that still are what was accepted, and those that can be: they are
    /// marked as unseen.
    let accepted: [SchemaBaseline.Accepted]
    let counted: Int
    /// Those that are not counted because the account, or this reading, did
    /// not see all of them.
    let unchecked: Set<SchemaObjectKey>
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

        var marks = Dictionary(accepted.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
        var kept: [SchemaBaseline.Accepted] = []
        var counted = 0
        var hidden: Set<SchemaObjectKey> = []
        var unread: Set<SchemaObjectKey> = []
        var asAccepted: [SchemaObjectKey: SchemaComparison.Entry]?
        for entry in comparison.entries {
            let own = marks.removeValue(forKey: entry.id)
            let isDifference = entry.isDifference
            let isUnread = entry.lacksMoreThanSource
            if isDifference, let own, own.mark == Self.mark(of: entry, in: comparison) {
                kept.append(own.unseen(false))
                // The mark says only that a part was not read, so a change of
                // that part leaves it as it is.
                if isUnread { unread.insert(entry.id) }
                continue
            }
            var standing: Standing?
            if let own { standing = try Self.standing(of: own, entry, in: comparison, current, settings) }
            if standing == .toldInFull {
                let before = try asAccepted ?? Self.entries(as: accepted, baseline, current, settings)
                asAccepted = before
                if let own, let then = before[entry.id], Self.isStillAccepted(own, then, entry, in: comparison) {
                    kept.append(SchemaBaselines.accepted(entry, in: comparison))
                    if isUnread { unread.insert(entry.id) }
                    continue
                }
                standing = .another
            }
            if standing != .same {
                if isDifference, !comparison.mayBeHidden(entry, lostRights: lostRights) {
                    counted += 1
                    continue
                }
                // As in the baseline, and all of it was read.
                guard isDifference || isUnread else { continue }
            }
            if isUnread { unread.insert(entry.id) } else { hidden.insert(entry.id) }
            if let own, standing != .another { kept.append(own.unseen(true)) }
        }
        // Those that are in neither schema now.
        let uncovered = comparison.uncovered.filter { $0.side == .target }.flatMap(\.schemas)
        for own in accepted where marks[own.key] == own {
            if let schema = own.database, uncovered.contains(schema) {
                kept.append(own.unseen(true))
            } else if comparison.mayHideTargets, own.sawEverything == true {
                hidden.insert(own.key)
                kept.append(own.unseen(true))
            }
            // Else it is gone. An account that did not see everything when it
            // was accepted cannot tell, and no row is left to take the answer
            // back. Once it is there again it counts.
        }
        problem = Self.problem(uncovered, lostRights: lostRights, hidden: hidden.count, unread: unread.count)
        self.accepted = kept
        self.counted = counted
        unchecked = hidden.union(unread)
    }

    /// What became of an object that was accepted and has another mark now.
    private enum Standing {
        /// All that can be seen of it is as it was accepted.
        case same
        /// The same, and nothing is hidden that was seen then. More of it can
        /// be told by now, or it is compared in another way.
        case toldInFull
        /// Something that can be seen is another.
        case another
        /// What it was then is not kept.
        case unknown
    }

    private static func standing(
        of own: SchemaBaseline.Accepted, _ entry: SchemaComparison.Entry, in comparison: SchemaComparison, _ current: SchemaSnapshot,
        _ settings: SchemaComparison.Settings
    ) throws -> Standing {
        guard let now = entry.target else { return comparison.mayHideTargets ? .same : .another }
        guard own.mark != absent else { return .another }
        guard now.definition != nil else { return .same }
        guard let then = own.state.flatMap(SchemaFile.object(from:)) else { return .unknown }
        func side(_ object: SchemaSnapshot.Object) -> SchemaSnapshot {
            var snapshot = SchemaSnapshot(
                engine: current.engine, version: current.version, readAt: current.readAt, schemas: [], objects: [object], facts: current.facts
            )
            snapshot.origin = comparison.targetOrigin
            return snapshot
        }
        let since = try SchemaComparison(source: side(then), target: side(now), settings: settings).entries
        guard since.count == 1, let change = since.first else { return .another }
        if change.outcome == .different {
            // A part that is missing for an account that saw everything then
            // can be hidden. For another one that sees the object it is gone.
            let canBeHidden = own.sawEverything == true && comparison.mayHideTargets && change.onlyLacks
            return canBeHidden ? .same : .another
        }
        return change.lacksMoreThanSource ? .same : .toldInFull
    }

    /// The baseline beside the present schema with each accepted object as it
    /// was then.
    private static func entries(
        as accepted: [SchemaBaseline.Accepted], _ baseline: SchemaSnapshot, _ current: SchemaSnapshot, _ settings: SchemaComparison.Settings
    ) throws -> [SchemaObjectKey: SchemaComparison.Entry] {
        let objects = accepted.compactMap { own in own.state.flatMap(SchemaFile.object(from:)) }
        let states = Dictionary(objects.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
        let then = current.with(current.objects.map { states[$0.key] ?? $0 })
        let entries = try SchemaComparison(source: baseline, target: then, settings: settings).entries
        return Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Whether what is told now and was not then, such as after a right was
    /// granted, is as in the baseline. Anything else of it nobody has seen, nor
    /// what was ignored then and is compared now.
    private static func isStillAccepted(
        _ own: SchemaBaseline.Accepted, _ then: SchemaComparison.Entry, _ entry: SchemaComparison.Entry, in comparison: SchemaComparison
    ) -> Bool {
        guard entry.isDifference, let ignored = own.ignored, comparison.spelling.target.ignored.isSuperset(of: ignored) else { return false }
        // Of an object that only the connection has, the baseline tells nothing.
        let isAsMuchTold = then.gaps == entry.gaps && then.unrecorded == entry.unrecorded
        guard entry.source != nil || isAsMuchTold else { return false }
        return then.outcome == entry.outcome && then.definition == entry.definition && told(then.rules) == told(entry.rules)
    }

    /// Without the values that are listed because the server did not give them.
    private static func told(_ rules: [TableRuleChange]) -> [TableRuleChange] {
        rules.compactMap { change -> TableRuleChange? in
            guard change.kind == .changed else { return change }
            let facts = change.facts.filter { $0.isUnreadable != true }
            if facts.isEmpty { return nil }
            return TableRuleChange(part: change.part, kind: change.kind, name: change.name, relation: change.relation, facts: facts)
        }
    }

    /// The first of them that holds. How many were not checked is told beside
    /// it.
    private static func problem(_ uncovered: [String], lostRights: Bool, hidden: Int, unread: Int) -> SchemaBaseline.Problem? {
        if !uncovered.isEmpty { return .schemas(uncovered) }
        if lostRights { return .rights }
        if hidden > 0 { return .hidden(hidden) }
        return unread > 0 ? .notRead(unread) : nil
    }

    private static let absent = "absent"

    /// Tells one state of a changed object from another. It is of the object
    /// as it was compared, so what is ignored or was not recorded is not in
    /// it.
    ///
    /// It is a hash of what this version of the app reads. Once a later one
    /// reads one more fact, what was accepted before counts again as soon as
    /// the baseline holds that fact too.
    static func mark(of entry: SchemaComparison.Entry, in comparison: SchemaComparison) -> String {
        guard let object = comparison.compared(entry, on: .target), let text = try? SchemaFile.text(of: object) else { return absent }
        return ContentHash.fnv1a64(text)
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
    ///   account what is missing in an object it still sees is a change. That
    ///   includes a column whose own right was revoked on MySQL and MariaDB,
    ///   which list a column only to an account with a right to it
    ///   (https://dev.mysql.com/doc/refman/8.4/en/information-schema-introduction.html).
    public func mayBeHidden(_ entry: Entry, lostRights: Bool) -> Bool {
        guard mayHideTargets else { return false }
        return entry.outcome == .onlyInSource || (lostRights && entry.onlyLacks)
    }
}

extension SchemaComparison.Entry {
    /// Whether nothing in the target is new or another, and something is
    /// missing.
    fileprivate var onlyLacks: Bool {
        // Beside a part that is missing, a value that was not given is listed
        // as a change.
        let isLacking = rules.allSatisfy { $0.kind == .removed || !$0.isChange }
        guard outcome == .different, targetName == nil, isLacking else { return false }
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

    /// Whether something was not read in the target that the source has. What
    /// the baseline itself lacks is told where the differences are listed: no
    /// later check could find it.
    fileprivate var lacksMoreThanSource: Bool {
        let all = gaps + unrecorded
        let known = Set(all.filter { $0.side == .source }.map { Lack(part: $0.part, fact: $0.fact) })
        let lacksAll = known.contains(Lack(part: nil, fact: nil)) || known.contains(Lack(part: nil, fact: "rules"))
        if lacksAll, target?.definition != nil { return false }
        return all.contains { gap in
            // The history of SQLite never has the type of such a column.
            guard gap.side == .target, gap.fact != "generated_type" else { return false }
            // Rules of an earlier version of the app name all constraints
            // where only the checks were hidden.
            if gap.fact == "checks", known.contains(Lack(part: nil, fact: "constraints")) { return false }
            return !known.contains(Lack(part: gap.part, fact: gap.fact)) && !known.contains(Lack(part: nil, fact: gap.fact))
        }
    }

    private struct Lack: Hashable { let part: String?, fact: String? }
}
