import BerryDriverKit
import Foundation

/// Classifies writes to a document, vector or search store by their
/// structure, since there is no statement text to parse. Deciding whether to
/// ask is left to the protection policy that SQL statements go through, so
/// this type knows nothing about production.
public enum DataSourceDangerGuard {
    /// What `change` does, with `display` as the command a confirmation
    /// shows for it.
    public static func classify(_ change: DataSourceChangeSet, display: String) -> [ClassifiedOperation] {
        let effect: WriteEffect
        var typedName: String?
        switch change {
        case .insert:
            effect = .dataWrite(.insert, hasTopLevelWhere: true)
        case .update:
            effect = .dataWrite(.update, hasTopLevelWhere: true)
        case .delete:
            effect = .dataWrite(.delete, hasTopLevelWhere: true)
        case .updateByFilter:
            effect = .dataWrite(.update, hasTopLevelWhere: !isUnfiltered(change))
        case .deleteByFilter:
            effect = .dataWrite(.delete, hasTopLevelWhere: !isUnfiltered(change))
        case .dropCollection(let collection):
            effect = .schemaDrop(.drop)
            typedName = collection
        case .dropIndex(_, let indexName):
            effect = .schemaDrop(.drop)
            typedName = indexName
        case .createIndex, .renameCollection:
            effect = .schemaChange
        }
        return [ClassifiedOperation(effect: effect, display: display, typedName: typedName)]
    }

    /// The writes `query` carries, with `display` as the command shown for
    /// it; empty for a read. Only an aggregation pipeline can write: a
    /// `$out` stage replaces its target collection with the pipeline's
    /// result
    /// (https://www.mongodb.com/docs/manual/reference/operator/aggregation/out/),
    /// so it is a drop that names the target, and a `$merge` stage writes
    /// the result into its target, updating every document it matches
    /// (https://www.mongodb.com/docs/manual/reference/operator/aggregation/merge/),
    /// so it is an update with no filter. Both are stages of the pipeline
    /// itself; the server refuses them inside `$facet` or `$lookup`.
    public static func classify(_ query: DataSourceQuery, display: String) -> [ClassifiedOperation] {
        guard case .mongoAggregate(_, let pipeline) = query else { return [] }
        var operations: [ClassifiedOperation] = []
        for stage in pipeline {
            guard case .object(let fields) = stage else { continue }
            for (name, argument) in fields {
                switch name {
                case "$out":
                    operations.append(ClassifiedOperation(
                        effect: .schemaDrop(.drop), display: display, typedName: targetCollection(argument, key: "coll")
                    ))
                case "$merge":
                    operations.append(ClassifiedOperation(
                        effect: .dataWrite(.update, hasTopLevelWhere: false), display: display
                    ))
                default:
                    break
                }
            }
        }
        return operations
    }

    /// Stages that only read
    /// (https://www.mongodb.com/docs/manual/reference/mql/aggregation-stages/).
    private static let readingStages: Set<String> = [
        "$addFields", "$bucket", "$bucketAuto", "$changeStream", "$changeStreamSplitLargeEvent", "$collStats", "$count",
        "$currentOp", "$densify", "$documents", "$facet", "$fill", "$geoNear", "$graphLookup", "$group", "$indexStats",
        "$limit", "$listLocalSessions", "$listSampledQueries", "$listSearchIndexes", "$listSessions", "$lookup", "$match",
        "$planCacheStats", "$project", "$querySettings", "$queryStats", "$rankFusion", "$redact", "$replaceRoot",
        "$replaceWith", "$sample", "$scoreFusion", "$search", "$searchMeta", "$set", "$setWindowFields",
        "$shardedDataDistribution", "$skip", "$sort", "$sortByCount", "$unionWith", "$unset", "$unwind", "$vectorSearch",
    ]

    /// Whether `query` has a stage that is not known to only read. A
    /// connection that asks about writes lets such a stage run; one in
    /// read-only mode does not.
    public static func hasUnprovenStage(_ query: DataSourceQuery) -> Bool {
        guard case .mongoAggregate(_, let pipeline) = query else { return false }
        return pipeline.contains { stage in
            guard case .object(let fields) = stage else { return true }
            return fields.contains { !readingStages.contains($0.0) }
        }
    }

    /// The collection a `$out` argument names: the string itself, or the
    /// `coll` field of its `{db, coll}` form.
    private static func targetCollection(_ argument: BerryDocument, key: String) -> String? {
        if case .string(let name) = argument { return name }
        if case .object = argument, case .string(let name)? = argument[key] { return name }
        return nil
    }

    /// Creating a user, with `display` as the command shown for it. The
    /// caller passes text that has the password masked.
    public static func classifyCreateUser(display: String) -> [ClassifiedOperation] {
        [ClassifiedOperation(effect: .privilege, display: display)]
    }

    /// Changing a user's password, with `display` as in `classifyCreateUser`.
    public static func classifyPasswordChange(display: String) -> [ClassifiedOperation] {
        [ClassifiedOperation(effect: .privilege, display: display)]
    }

    /// Dropping `username`, which a confirmation asks to be typed.
    public static func classifyDropUser(username: String, display: String) -> [ClassifiedOperation] {
        [ClassifiedOperation(effect: .accountDrop, display: display, typedName: username)]
    }

    /// Creating a collection, an index of a search store or a point set.
    public static func classifyCreateCollection(display: String) -> [ClassifiedOperation] {
        [ClassifiedOperation(effect: .schemaChange, display: display)]
    }

    /// True for a delete or an update whose filter is empty: it matches
    /// every document in the collection, the same risk as a SQL `DELETE` or
    /// `UPDATE` without `WHERE`.
    public static func isUnfiltered(_ change: DataSourceChangeSet) -> Bool {
        switch change {
        case .deleteByFilter(_, let filter, _), .updateByFilter(_, let filter, _, _, _):
            return isEmptyDocument(filter)
        case .insert, .update, .delete, .dropCollection, .createIndex, .dropIndex, .renameCollection:
            return false
        }
    }

    /// Throws for a delete by an id that is missing, null or empty. Such a
    /// delete names no document, and must never become one of all documents:
    /// that is a `.deleteByFilter` with an empty filter. Every driver calls
    /// this before it writes, and a caller that asks for a confirmation calls
    /// it for the whole batch before it asks.
    public static func requireDocumentID(_ change: DataSourceChangeSet) throws {
        if case .delete(_, let id) = change, isEmptyDocument(id) { throw DataSourceError.deleteWithoutID }
    }

    /// `.null`, an empty object and an empty string all stand for "no
    /// filter", and for no id.
    private static func isEmptyDocument(_ document: BerryDocument) -> Bool {
        switch document {
        case .null: return true
        case .object(let fields): return fields.isEmpty
        case .string(let text): return text.isEmpty
        default: return false
        }
    }
}
