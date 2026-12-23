import Foundation

/// The update that turns a MongoDB document into the edited copy of it.
public enum MongoDocumentEdit {
    public enum Problem: Error, Equatable, LocalizedError {
        case changedID

        public var errorDescription: String? {
            String(
                localized: "The _id of a document cannot change. Put it back, or insert a new document.",
                bundle: dataSourceKitModuleBundle
            )
        }
    }

    /// Nil when nothing changed. The update sets and unsets the changed
    /// paths and nothing else, so a field changed elsewhere in the meantime
    /// is left alone. Its filter also asks for the values the changed fields
    /// had in `opened`: it matches no document when one of them is different
    /// by now.
    ///
    /// The document is replaced as a whole when a path cannot say what
    /// changed: the order of fields, a repeated name, or a name that is
    /// empty, holds a dot or starts with `$`
    /// (https://www.mongodb.com/docs/manual/core/dot-dollar-considerations/).
    /// The filter then asks for the whole document as it was opened.
    public static func change(
        collection: String, opened: BerryDocument, edited: BerryDocument
    ) throws -> DataSourceChangeSet? {
        guard case .object(let before) = opened, case .object(let after) = edited else { return nil }
        guard isStoredAlike(opened["_id"] ?? .null, edited["_id"] ?? .null) else { throw Problem.changedID }
        guard !isStoredAlike(opened, edited) else { return nil }

        let id = ("_id", opened["_id"] ?? .null)
        guard let changes = Changes(from: before, to: after) else {
            // The stage form, with `$literal`, takes any field name; a plain
            // replacement document is refused when a name starts with `$`.
            return .updateByFilter(
                collection: collection,
                filter: .object([id, ("$expr", equal("$$ROOT", opened))]),
                update: .array([.object([("$replaceWith", literal(edited))])]),
                multi: false
            )
        }

        var filter = [id]
        var expected: [BerryDocument] = []
        for (name, value) in changes.topLevel {
            if let value {
                expected.append(equal("$" + name, value))
            } else {
                filter.append((name, .object([("$exists", .bool(false))])))
            }
        }
        if !expected.isEmpty { filter.append(("$expr", .object([("$and", .array(expected))]))) }
        var update: [(String, BerryDocument)] = []
        if !changes.set.isEmpty { update.append(("$set", .object(changes.set))) }
        if !changes.unset.isEmpty { update.append(("$unset", .object(changes.unset))) }
        return .updateByFilter(collection: collection, filter: .object(filter), update: .object(update), multi: false)
    }

    private static func literal(_ value: BerryDocument) -> BerryDocument {
        .object([("$literal", value)])
    }

    /// An aggregation comparison, which takes an array as one value. The
    /// query form `{field: value}` also matches an array that holds `value`.
    private static func equal(_ expression: String, _ value: BerryDocument) -> BerryDocument {
        .object([("$eq", .array([.string(expression), literal(value)]))])
    }

    /// Whether the server stores the same for both. `==` says so of more:
    /// it compares strings by Unicode equivalence, so that an accent typed
    /// as its own character changes nothing, and `-0.0` with `0.0` by value.
    private static func isStoredAlike(_ one: BerryDocument, _ other: BerryDocument) -> Bool {
        switch (one, other) {
        case let (.string(a), .string(b)):
            return a.utf8.elementsEqual(b.utf8)
        case let (.double(a), .double(b)):
            return a.bitPattern == b.bitPattern || (a.isNaN && b.isNaN)
        case let (.vector(a), .vector(b)):
            return a.map(\.bitPattern) == b.map(\.bitPattern)
        case let (.array(a), .array(b)):
            return a.count == b.count && zip(a, b).allSatisfy { isStoredAlike($0, $1) }
        case let (.object(a), .object(b)):
            return a.count == b.count && zip(a, b).allSatisfy { old, new in
                old.0.utf8.elementsEqual(new.0.utf8) && isStoredAlike(old.1, new.1)
            }
        case (.bson, .bson):
            return one == other && ExtendedJSON.text(one).utf8.elementsEqual(ExtendedJSON.text(other).utf8)
        default:
            return one == other
        }
    }

    private struct Changes {
        var set: [(String, BerryDocument)] = []
        var unset: [(String, BerryDocument)] = []
        /// The changed fields of the document itself, with the value each
        /// had; nil for one that was added.
        var topLevel: [(name: String, opened: BerryDocument?)] = []

        /// Nil when paths cannot express the change.
        init?(from before: [(String, BerryDocument)], to after: [(String, BerryDocument)]) {
            guard collect(from: before, to: after, prefix: "") else { return nil }
        }

        private mutating func collect(
            from before: [(String, BerryDocument)], to after: [(String, BerryDocument)], prefix: String
        ) -> Bool {
            // Names by their bytes, as the server tells fields apart.
            let oldNames = before.map { Array($0.0.utf8) }
            let newNames = after.map { Array($0.0.utf8) }
            let old = Dictionary(zip(oldNames, before.map(\.1)), uniquingKeysWith: { first, _ in first })
            let new = Dictionary(zip(newNames, after.map(\.1)), uniquingKeysWith: { first, _ in first })
            guard old.count == before.count, new.count == after.count,
                  oldNames.filter({ new[$0] != nil }) == newNames.filter({ old[$0] != nil })
            else { return false }

            for (key, (name, value)) in zip(newNames, after) {
                let opened = old[key]
                if let opened, isStoredAlike(opened, value) { continue }
                guard Self.isPathName(name) else { return false }
                if prefix.isEmpty { topLevel.append((name, opened)) }
                if case .object(let inner)? = opened, case .object(let edited) = value {
                    guard collect(from: inner, to: edited, prefix: prefix + name + ".") else { return false }
                } else {
                    set.append((prefix + name, value))
                }
            }
            for (key, (name, value)) in zip(oldNames, before) where new[key] == nil {
                guard Self.isPathName(name) else { return false }
                if prefix.isEmpty { topLevel.append((name, value)) }
                unset.append((prefix + name, .string("")))
            }
            return true
        }

        private static func isPathName(_ name: String) -> Bool {
            !name.isEmpty && !name.hasPrefix("$") && !name.contains(".")
        }
    }
}
