import BerryStore
import Foundation

/// What the entries of a file, or of another database, would change. It is
/// made by `SchemaAnnotations.merge` and written by nothing but
/// `SchemaAnnotations.apply`. It has no public initializer: it carries what it
/// was compared with, and without that a text could be overwritten unseen.
///
/// A text that a person confirmed, or dismissed a finding with, wins over a
/// suggested one. Of two suggestions, or of two texts of people with one value
/// and one state, the later stays. Two people who wrote different values, or of
/// whom one confirmed and one dismissed, are a conflict, whichever is later:
/// the clocks of two computers do not say who is right. An entry in a state of
/// a later version is added, and never replaces one or is replaced. Where both
/// have the same value, the one that stays also gets what a later version added
/// to the other.
public struct AnnotationMerge: Sendable {
    public struct Conflict: Sendable, Identifiable {
        public struct ID: Sendable, Hashable {
            public let place: SchemaAnnotation.Place
            public let field: SchemaAnnotation.Field

            public init(place: SchemaAnnotation.Place, field: SchemaAnnotation.Field) {
                self.place = place
                self.field = field
            }
        }

        /// Nil when the entry was removed since a person saw it, which
        /// `SchemaAnnotations.confirm` finds. A merge has none of these.
        public let mine: SchemaAnnotation?
        public let theirs: SchemaAnnotation
        public var takesTheirs = false

        public init(mine: SchemaAnnotation?, theirs: SchemaAnnotation, takesTheirs: Bool = false) {
            self.mine = mine
            self.theirs = theirs
            self.takesTheirs = takesTheirs
        }

        public var id: ID { ID(place: theirs.place, field: theirs.field) }
    }

    /// The entries as they would be saved.
    public let added, updated: [SchemaAnnotation]
    public let unchanged: Int
    public var conflicts: [Conflict]
    /// The schema here for a schema of the file, where the two differ.
    public let schemas: [String: String]
    /// In the file and not in the schema. They are kept, as entries to move.
    /// Nil when no schema was given to look in.
    public let withoutObject: Int?
    /// How many of `added` are among them.
    public let addedWithoutObject: Int
    /// What was not taken from the file, by names to show.
    public let leftOut: AnnotationFile.LeftOut

    /// Those that `updated` replaces, in its order.
    private let before: [SchemaAnnotation]

    /// - Parameter theirs: one for each field of a place, by `rule`.
    /// - Parameter lost: those whose place the schema does not have.
    init(
        mine: [SchemaAnnotation], theirs: [SchemaAnnotation], rule: NameRule, schemas: [String: String], withoutObject: Int?,
        lost: Set<Conflict.ID>, leftOut: AnnotationFile.LeftOut
    ) {
        var index = PlaceIndex<Int>(rule)
        for (place, entry) in mine.enumerated() { index.insert(place, at: entry.parts) }
        var added: [SchemaAnnotation] = [], updated: [SchemaAnnotation] = [], before: [SchemaAnnotation] = []
        var conflicts: [Conflict] = []
        var unchanged = 0
        for entry in theirs {
            guard let match = index[entry.parts] else {
                added.append(entry)
                continue
            }
            let own = mine[match]
            let other = entry.moved(to: own.place)
            let decision = Self.decision(own, other)
            guard decision != .ask else {
                conflicts.append(Conflict(mine: own, theirs: other))
                continue
            }
            var result = decision == .take ? other : own
            if Self.isKnown(own), Self.isKnown(other) { result.keepUnknownKeys(of: decision == .take ? own : other) }
            if result == own {
                unchanged += 1
            } else {
                updated.append(result)
                before.append(own)
            }
        }
        (self.added, self.updated, self.before, self.unchanged) = (added, updated, before, unchanged)
        self.conflicts = conflicts
        self.schemas = schemas
        self.withoutObject = withoutObject
        addedWithoutObject = added.count(where: { lost.contains(.init(place: $0.place, field: $0.field)) })
        self.leftOut = leftOut
    }

    private enum Decision { case keep, take, ask }

    private static func isKnown(_ entry: SchemaAnnotation) -> Bool { entry.state == .suggested || entry.state.isOfAPerson }

    private static func decision(_ mine: SchemaAnnotation, _ theirs: SchemaAnnotation) -> Decision {
        guard isKnown(mine), isKnown(theirs) else { return .keep }
        guard mine.state.isOfAPerson == theirs.state.isOfAPerson else { return theirs.state.isOfAPerson ? .take : .keep }
        if mine.state.isOfAPerson, mine.value != theirs.value || mine.state != theirs.state { return .ask }
        return theirs.changedAt > mine.changedAt ? .take : .keep
    }

    /// How many entries `apply` would save.
    public var saves: Int { added.count + replacements.count }

    /// `updated`, each with the text here that it takes the place of.
    public var changes: [(old: SchemaAnnotation, new: SchemaAnnotation)] { zip(before, updated).map { (old: $0, new: $1) } }

    /// What is replaced, as it was then, with what takes its place.
    var replacements: [(mine: SchemaAnnotation, theirs: SchemaAnnotation)] {
        let decided = conflicts.compactMap { conflict -> (mine: SchemaAnnotation, theirs: SchemaAnnotation)? in
            guard conflict.takesTheirs, let mine = conflict.mine else { return nil }
            return (mine: mine, theirs: conflict.theirs)
        }
        return changes.map { (mine: $0.old, theirs: $0.new) } + decided
    }
}
