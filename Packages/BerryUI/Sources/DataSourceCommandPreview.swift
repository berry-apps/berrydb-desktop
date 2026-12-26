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
            return "PUT /collections/\(collection)/points\n\(json(PointID.jsonObject(ofPoint: document)))"
        case .update(let collection, let id, let patch):
            return qdrantUpdate(collection, id, patch)
        case .delete(let collection, let id):
            return "POST /collections/\(collection)/points/delete\n{ \"points\": [\(json(jsonID(id)))] }"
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

    /// The request `QdrantConnection` makes of a patch: only the vectors and
    /// the fields of the payload that are in it.
    private static func qdrantUpdate(_ collection: String, _ id: BerryDocument, _ patch: BerryDocument) -> String {
        let points: [Any] = [jsonID(id)]
        var operations: [(name: String, body: [String: Any])] = []
        if let vector = patch["vector"] {
            let point: [String: Any] = ["id": jsonID(id), "vector": vector.jsonObject]
            operations.append((name: "update_vectors", body: ["points": [point]]))
        }
        if let names = patch["removedVectors"] {
            operations.append((name: "delete_vectors", body: ["points": points, "vector": names.jsonObject]))
        }
        if let payload = patch["payload"] {
            operations.append((name: "set_payload", body: ["payload": payload.jsonObject, "points": points]))
        }
        if case .array(let names)? = patch["removedPayload"] {
            let keys = names.compactMap { name -> String? in
                guard case .string(let text) = name else { return nil }
                return DocumentFilter.payloadKey(text)
            }
            operations.append((name: "delete_payload", body: ["keys": keys, "points": points]))
        }
        let path = "/collections/\(collection)/points"
        if operations.count == 1, let only = operations.first {
            if only.name == "update_vectors" { return "PUT \(path)/vectors\n\(json(only.body))" }
            if only.name == "set_payload" { return "POST \(path)/payload\n\(json(only.body))" }
        }
        let all: [[String: Any]] = operations.map { [$0.name: $0.body] }
        let batch: [String: Any] = ["operations": all]
        return "POST \(path)/batch\n\(json(batch))"
    }

    private static func elasticsearch(_ change: DataSourceChangeSet) -> String {
        switch change {
        case .insert(let index, let document):
            guard case .object(let fields) = document else { return "POST /\(index)/_doc\n\(json(document))" }
            // The `_id` is in the path and no field of the document.
            let body = json(.object(fields.filter { $0.0 != "_id" }))
            guard var target = document["_id"].flatMap({ ElasticsearchDocumentID($0) }) else { return "POST /\(index)/_doc\n\(body)" }
            // It is sent to the index that the write names.
            target.index = nil
            return "PUT \(path(to: target.document, in: index, "_doc"))\n\(body)"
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
        // The one character that would make the id look like two parts.
        let documentID = target.id.replacingOccurrences(of: "/", with: "%2F")
        return "/\(target.index ?? index)/\(endpoint)/\(documentID)\(query)"
    }

    /// The id of a point as the server has it, see `PointID.jsonObject(ofPoint:)`.
    private static func jsonID(_ id: BerryDocument) -> Any { PointID(id)?.jsonObject ?? id.jsonObject }

    private static func json(_ document: BerryDocument) -> String { json(document.jsonObject) }

    private static func json(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]
        ), let string = String(data: data, encoding: .utf8) else {
            return "null"
        }
        return string
    }
}
