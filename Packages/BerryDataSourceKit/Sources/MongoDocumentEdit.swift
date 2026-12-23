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
        guard edited["_id"] == opened["_id"] else { throw Problem.changedID }
        guard opened != edited else { return nil }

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
        for name in changes.topLevelNames {
            if let value = opened[name] {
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

    private struct Changes {
        var set: [(String, BerryDocument)] = []
        var unset: [(String, BerryDocument)] = []
        var topLevelNames: [String] = []

        /// Nil when paths cannot express the change.
        init?(from before: [(String, BerryDocument)], to after: [(String, BerryDocument)]) {
            guard collect(from: before, to: after, prefix: "") else { return nil }
        }

        private mutating func collect(
            from before: [(String, BerryDocument)], to after: [(String, BerryDocument)], prefix: String
        ) -> Bool {
            let old = Dictionary(before, uniquingKeysWith: { first, _ in first })
            let new = Dictionary(after, uniquingKeysWith: { first, _ in first })
            guard old.count == before.count, new.count == after.count,
                  before.map(\.0).filter({ new[$0] != nil }) == after.map(\.0).filter({ old[$0] != nil })
            else { return false }

            for (name, value) in after where old[name] != value {
                guard Self.isPathName(name) else { return false }
                if prefix.isEmpty { topLevelNames.append(name) }
                if case .object(let inner)? = old[name], case .object(let edited) = value {
                    guard collect(from: inner, to: edited, prefix: prefix + name + ".") else { return false }
                } else {
                    set.append((prefix + name, value))
                }
            }
            for (name, _) in before where new[name] == nil {
                guard Self.isPathName(name) else { return false }
                if prefix.isEmpty { topLevelNames.append(name) }
                unset.append((prefix + name, .string("")))
            }
            return true
        }

        private static func isPathName(_ name: String) -> Bool {
            !name.isEmpty && !name.hasPrefix("$") && !name.contains(".")
        }
    }
}
