import Foundation

/// The update that turns a MongoDB document into the edited copy of it.
enum MongoDocumentEdit {
    /// The update sets and unsets the changed paths and nothing else, so a
    /// field changed elsewhere in the meantime is left alone. Its filter also
    /// asks for the values the changed fields of the document had in
    /// `opened`: it matches no document when one of them is different by now.
    ///
    /// Only another order of the fields or a repeated name takes a
    /// replacement of the whole document. The filter then asks for all of it
    /// as it was opened.
    ///
    /// A collection without a collation of its own compares texts byte by
    /// byte already. It is not asked to, since a server that speaks the
    /// protocol but knows no collations refuses the update for it.
    static func command(
        for difference: DocumentDifference, from opened: BerryDocument, to edited: BerryDocument, in collection: String,
        hasOwnCollation: Bool
    ) -> DataSourceChangeSet {
        func collation(_ compared: [BerryDocument]) -> BerryDocument? {
            hasOwnCollation ? exact(for: .array(compared)) : nil
        }
        let id = ("_id", opened["_id"] ?? .null)
        guard !difference.isReordered else {
            // The stage form, with `$literal`, takes any field name; a plain
            // replacement document is refused when a name starts with `$`.
            var values: [BerryDocument] = []
            if case .object(let fields) = opened { values = fields.filter { $0.0 != "_id" }.map(\.1) }
            return .updateByFilter(
                collection: collection,
                filter: .object([id, ("$expr", equal("$$ROOT", opened))]),
                update: .array([.object([("$replaceWith", literal(edited))])]),
                multi: false, collation: collation(values)
            )
        }

        let steps = DocumentEdit.steps(difference.changes[...], in: edited)
        var filter = [id]
        var expected: [BerryDocument] = []
        for (name, _) in steps {
            let value = opened.field(named: name)
            if !DocumentFilter.isPathName(name) {
                expected.append(DocumentFilter.comparison(ofField: name, with: value))
            } else if let value {
                expected.append(equal("$" + name, value))
            } else {
                filter.append((name, .object([("$exists", .bool(false))])))
            }
        }
        if !expected.isEmpty { filter.append(("$expr", .object([("$and", .array(expected))]))) }
        let hasPaths = difference.changes.allSatisfy { $0.path.allSatisfy(DocumentFilter.isPathName) }
        let update: BerryDocument
        if hasPaths {
            update = modifiers(difference.changes)
        } else {
            update = .array(steps.map { stage($0.name, edited.field(named: $0.name)) })
        }
        let compared = steps.compactMap { opened.field(named: $0.name) }
        return .updateByFilter(
            collection: collection, filter: .object(filter), update: update, multi: false,
            collation: collation(compared)
        )
    }

    /// Compares texts byte by byte. A collection can have a collation of its
    /// own, and with one that ignores case "Ann" would still be found once
    /// somebody has made it "ANN"
    /// (https://www.mongodb.com/docs/manual/reference/collation/). Nil when
    /// `values` hold no text, since a collation is about nothing else.
    ///
    /// The `_id` is not one of them. It is unique under the collation of the
    /// collection, and its index is of no use to a filter with another one.
    private static func exact(for values: BerryDocument) -> BerryDocument? {
        func holdsText(_ value: BerryDocument) -> Bool {
            switch value {
            case .string: true
            case .array(let items): items.contains { holdsText($0) }
            case .object(let fields): fields.contains { holdsText($0.1) }
            default: false
            }
        }
        return holdsText(values) ? .object([("locale", .string("simple"))]) : nil
    }

    private static func modifiers(_ changes: [DocumentChange]) -> BerryDocument {
        var set: [(String, BerryDocument)] = []
        var unset: [(String, BerryDocument)] = []
        for change in changes {
            let path = change.path.joined(separator: ".")
            if let new = change.new { set.append((path, new)) } else { unset.append((path, .string(""))) }
        }
        var update: [(String, BerryDocument)] = []
        if !set.isEmpty { update.append(("$set", .object(set))) }
        if !unset.isEmpty { update.append(("$unset", .object(unset))) }
        return .object(update)
    }

    // MARK: Names no path can say

    /// A path cannot name a field that is called `a.b`, `$a` or nothing
    /// (https://www.mongodb.com/docs/manual/core/dot-dollar-considerations/),
    /// while `$setField` can, in MongoDB 5.0 and later
    /// (https://www.mongodb.com/docs/manual/reference/operator/aggregation/setField/).
    /// It takes one name and no path, so a field of the document is written
    /// as a whole when something in it changed. The filter asks for all of
    /// what it held.
    private static func stage(_ name: String, _ value: BerryDocument?) -> BerryDocument {
        var new = BerryDocument.string("$$REMOVE")
        if let value { new = literal(value) }
        let setField: [(String, BerryDocument)] = [
            ("field", literal(.string(name))), ("input", .string("$$ROOT")), ("value", new),
        ]
        return .object([("$replaceWith", .object([("$setField", .object(setField))]))])
    }

    private static func literal(_ value: BerryDocument) -> BerryDocument {
        .object([("$literal", value)])
    }

    /// An aggregation comparison, which takes an array as one value. The
    /// query form `{field: value}` also matches an array that holds `value`.
    private static func equal(_ expression: String, _ value: BerryDocument) -> BerryDocument {
        .object([("$eq", .array([.string(expression), literal(value)]))])
    }
}
