/// A diagram in a text format, with what that format could not say about it.
public struct WrittenDiagram: Sendable, Equatable {
    public let text: String
    /// In the order of `TextLoss.Kind`, each kind once.
    public let losses: [TextLoss]
}

/// One kind of thing that the text leaves out or says less exactly than the
/// diagram. A sentence about it is up to the caller, in the reader's language.
public struct TextLoss: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        // What is missing from the diagram itself.
        case columnsNotRead
        case uniqueKeysNotRead
        case columnsLeftOut

        case parentNotKnown
        case parentNotOnDiagram
        /// The columns that the key refers to are not all known. Mermaid has
        /// the relationship without them, and DBML, which relates columns,
        /// has none.
        case keyColumnsNotKnown
        /// DBML takes one relationship between the same columns, and none
        /// from a column to itself.
        case repeatedKeys

        // Relationships that say more than the database promises.
        case notEnforced
        case notValidated
        /// The database checks the key on some connections only, or does not
        /// say whether every row follows it.
        case enforcementNotKnown
        case periods

        // What the format has no place for.
        /// Keys that the diagram has a line for and DBML takes no
        /// relationship for: `keyColumnsNotKnown`, `repeatedKeys`, `periods`.
        case keysInComments
        /// DBML needs a column in every table.
        case tablesWithoutColumns
        /// Names, or the type of a column, that the text or its drawing shows
        /// in another way.
        case names
        case schemaName
        case nullability
        case uniqueKeys
        case keyNames
        case actions
        /// ON DELETE sets some of the key's columns only.
        case actionColumns

        // What a program that reads the text may do with it.
        /// Mermaid 11 draws one of several keys from a table to itself.
        case severalSelfReferences
        /// Longer than Mermaid draws without a change to its settings.
        case tooLongToDraw
    }

    public let kind: Kind
    /// The tables, columns or keys it is about, as they are named in the
    /// database: `orders`, `orders.status`, `orders.(day, gate)`. Empty when
    /// it is about the whole text. The names come from the database, so
    /// whoever shows them has to expect any character.
    public let subjects: [String]
}

struct TextLosses {
    private var subjects: [TextLoss.Kind: [String]] = [:]

    mutating func add(_ kind: TextLoss.Kind, _ subject: String? = nil) {
        subjects[kind, default: []] += subject.map { [$0] } ?? []
    }

    var list: [TextLoss] {
        TextLoss.Kind.allCases.compactMap { kind in subjects[kind].map { TextLoss(kind: kind, subjects: $0) } }
    }
}
