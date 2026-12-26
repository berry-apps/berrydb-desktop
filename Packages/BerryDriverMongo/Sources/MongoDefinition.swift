import BerryDataSourceKit

/// What a definition read from `listCollections` and `listIndexes` becomes in
/// the commands that make the collection again.
enum MongoDefinition {
    /// A check of new documents. It is set after the documents are there,
    /// because it can be younger than some of them.
    private static let validationFields: Set<String> = ["validator", "validationLevel", "validationAction"]

    /// `required` makes a view one: without it an empty collection would take
    /// its place.
    static func options(
        of definition: BerryDocument
    ) -> (required: [(String, BerryDocument)], settings: RefusedSetting.Settings) {
        let options = (definition["options"] ?? .null).fields.filter { !validationFields.contains($0.0) }
        let isView: ((String, BerryDocument)) -> Bool = { $0.0 == "viewOn" || $0.0 == "pipeline" }
        let settings = options.filter { !isView($0) }.map { (name: $0.0, value: withoutVersion($0.1, of: $0.0)) }
        return (options.filter(isView), settings)
    }

    static func validation(of definition: BerryDocument) -> [(String, BerryDocument)] {
        (definition["options"] ?? .null).fields.filter { validationFields.contains($0.0) }
    }

    struct Index {
        var name: String
        var keys: BerryDocument
        var options: [(String, BerryDocument)]
    }

    /// Without those that come with the collection. The version of an index
    /// and its namespace are the server's.
    static func indexes(of definition: BerryDocument) -> [Index] {
        guard case .array(let all)? = definition["indexes"] else { return [] }
        return all.compactMap { index in
            guard let keys = index["key"], case .string(let name)? = index["name"],
                  name != "_id_", index["clustered"] == nil
            else { return nil }
            let options = index.fields.filter { !["key", "v", "ns"].contains($0.0) }
            return Index(name: name, keys: keys, options: options.map { ($0.0, withoutVersion($0.1, of: $0.0)) })
        }
    }

    /// A collation names the version of the sorting rules it was made with,
    /// and a server that has another one refuses it, as
    /// `IncompatibleCollationVersion`
    /// (https://www.mongodb.com/docs/manual/reference/error-codes/).
    private static func withoutVersion(_ value: BerryDocument, of name: String) -> BerryDocument {
        guard name == "collation" else { return value }
        return .object(value.fields.filter { $0.0 != "version" })
    }
}
