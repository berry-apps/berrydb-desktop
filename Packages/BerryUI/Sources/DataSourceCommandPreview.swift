import BerryDataSourceKit
import Foundation

/// Native-command preview for a `DataSourceChangeSet` (sibling,
/// — shown before every write via
/// `WorkspaceViewModel.applyDataSourceWrite`, same "preview then apply" rule
/// as SQL's `ChangeSet.statements()`. Pseudo-mongosh for Mongo, with values in
/// Extended JSON so that a date is told from a string and fields stand in the
/// order they are sent; the literal REST method/path/JSON body for Qdrant.
public enum DataSourceCommandPreview {
    public static func render(_ change: DataSourceChangeSet, kind: DataSourceKind) -> String {
        switch kind {
        case .document: return mongo(change)
        case .vector: return qdrant(change)
        case .search: return elasticsearch(change)
        }
    }

    /// The command that creates `ref`, shown in the write confirmation.
    /// MongoDB and Elasticsearch take no options here; Qdrant is sent the
    /// vector size and distance the sheet collected.
    public static func renderCreateCollection(
        _ ref: CollectionRef, options: BerryDocument, kind: DataSourceKind
    ) -> String {
        switch kind {
        case .document: return "db.createCollection(\"\(ref.name)\")"
        case .vector: return "PUT /collections/\(ref.name)\n\(json(options))"
        case .search: return "PUT /\(ref.name)"
        }
    }

    /// An aggregation as the mongosh command it maps to, shown in the
    /// confirmation of a pipeline that writes.
    public static func renderAggregate(collection: String, pipeline: [BerryDocument]) -> String {
        "\(MongoShellText.collection(collection)).aggregate(\(ExtendedJSON.text(.array(pipeline))))"
    }

    private static func mongo(_ change: DataSourceChangeSet) -> String {
        switch change {
        case .insert(let collection, let document):
            return "\(MongoShellText.collection(collection)).insertOne(\(ExtendedJSON.text(document)))"
        case .update(let collection, let id, let patch):
            return "\(MongoShellText.collection(collection)).updateOne({ _id: \(ExtendedJSON.text(id)) }, { $set: \(ExtendedJSON.text(patch)) })"
        case .delete(let collection, let id):
            return "\(MongoShellText.collection(collection)).deleteOne({ _id: \(ExtendedJSON.text(id)) })"
        case .updateByFilter(let collection, let filter, let update, let multi, let collation):
            let options = collation.map { ", { collation: \(ExtendedJSON.text($0)) }" } ?? ""
            return "\(MongoShellText.collection(collection)).\(multi ? "updateMany" : "updateOne")(\(ExtendedJSON.text(filter)), \(ExtendedJSON.text(update))\(options))"
        case .deleteByFilter(let collection, let filter, let multi):
            return "\(MongoShellText.collection(collection)).\(multi ? "deleteMany" : "deleteOne")(\(ExtendedJSON.text(filter)))"
        case .dropCollection(let collection):
            return "\(MongoShellText.collection(collection)).drop()"
        case .createIndex(let collection, let keys, let options):
            if let options {
                return "\(MongoShellText.collection(collection)).createIndex(\(ExtendedJSON.text(keys)), \(ExtendedJSON.text(options)))"
            }
            return "\(MongoShellText.collection(collection)).createIndex(\(ExtendedJSON.text(keys)))"
        case .dropIndex(let collection, let indexName):
            return "\(MongoShellText.collection(collection)).dropIndex(\"\(indexName)\")"
        case .renameCollection(let collection, let newName):
            return "\(MongoShellText.collection(collection)).renameCollection(\"\(newName)\")"
        }
    }

    private static func qdrant(_ change: DataSourceChangeSet) -> String {
        switch change {
        case .insert(let collection, let document):
            return "PUT /collections/\(collection)/points\n\(json(document))"
        case .update(let collection, let id, let patch):
            return qdrantUpdate(collection, id, patch)
        case .delete(let collection, let id):
            return "POST /collections/\(collection)/points/delete\n{ \"points\": [\(json(id))] }"
        case .updateByFilter(let collection, let filter, let update, _, _):
            return "PUT /collections/\(collection)/points (filter)\n\(json(filter))\n\(json(update))"
        case .deleteByFilter(let collection, let filter, _):
            return "POST /collections/\(collection)/points/delete\n{ \"filter\": \(json(filter)) }"
        case .dropCollection(let collection):
            return "DELETE /collections/\(collection)"
        case .createIndex, .dropIndex:
            return "(index management is not supported for Qdrant)"
        case .renameCollection(let collection, let newName):
            return "(rename is not supported for Qdrant: \(collection) → \(newName))"
        }
    }

    /// The request `QdrantConnection` makes of a patch: the whole point with
    /// its vector, or only fields of its payload.
    private static func qdrantUpdate(_ collection: String, _ id: BerryDocument, _ patch: BerryDocument) -> String {
        if patch["vector"] != nil, case .object(let fields) = patch {
            let point = BerryDocument.object([("id", id)] + fields)
            return "PUT /collections/\(collection)/points\n\(json(.object([("points", .array([point]))])))"
        }
        let points = ("points", BerryDocument.array([id]))
        let set = patch["payload"].map { BerryDocument.object([("payload", $0), points]) }
        guard case .array(let names)? = patch["removedPayload"] else {
            return "POST /collections/\(collection)/points/payload\n\(json(set ?? .null))"
        }
        let keys = names.compactMap { name -> BerryDocument? in
            guard case .string(let text) = name else { return nil }
            return DocumentFilter.payloadKey(text).map { .string($0) }
        }
        var operations: [BerryDocument] = []
        if let set { operations.append(.object([("set_payload", set)])) }
        operations.append(.object([("delete_payload", .object([("keys", .array(keys)), points]))]))
        return "POST /collections/\(collection)/points/batch\n\(json(.object([("operations", .array(operations))])))"
    }

    private static func elasticsearch(_ change: DataSourceChangeSet) -> String {
        switch change {
        case .insert(let index, let document):
            guard case .object(let fields) = document else { return "POST /\(index)/_doc\n\(json(document))" }
            // The `_id` is in the path and no field of the document.
            let body = json(.object(fields.filter { $0.0 != "_id" }))
            guard let id = document["_id"], ElasticsearchDocumentID(id) != nil else { return "POST /\(index)/_doc\n\(body)" }
            return "PUT \(path(to: id, in: index, "_doc"))\n\(body)"
        case .update(let index, let id, let patch):
            return "POST \(path(to: id, in: index, "_update"))\n\(json(DocumentEdit.elasticsearchBody(patch)))"
        case .delete(let index, let id):
            return "DELETE \(path(to: id, in: index, "_doc"))"
        case .updateByFilter:
            return "(filter-based bulk update is not supported for Elasticsearch — no Painless script support in v1)"
        case .deleteByFilter(let index, let filter, _):
            return "POST /\(index)/_delete_by_query\n{ \"query\": \(json(filter)) }"
        case .dropCollection(let index):
            return "DELETE /\(index)"
        case .createIndex, .dropIndex:
            return "(index management is not supported for Elasticsearch — every field is indexed automatically)"
        case .renameCollection(let index, let newName):
            return "(rename is not supported for Elasticsearch: \(index) → \(newName))"
        }
    }

    /// The path of a request for one document, with the parameters that name
    /// it and the state it has to be in.
    private static func path(to id: BerryDocument, in index: String, _ endpoint: String) -> String {
        guard let target = ElasticsearchDocumentID(id) else { return "/\(index)/\(endpoint)/\(json(id))" }
        let parameters = target.parameters.map { "\($0.name)=\($0.value)" }
        let query = parameters.isEmpty ? "" : "?" + parameters.joined(separator: "&")
        return "/\(target.index ?? index)/\(endpoint)/\(target.id)\(query)"
    }

    private static func json(_ document: BerryDocument) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: document.jsonObject, options: [.sortedKeys, .fragmentsAllowed]
        ), let string = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return string
    }
}
