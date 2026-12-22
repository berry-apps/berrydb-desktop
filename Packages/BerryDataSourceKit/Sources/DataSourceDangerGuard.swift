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
            effect = .dataWrite(.delete, hasTopLevelWhere: !isUnfiltered(change))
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

    /// Dropping `username`, which a confirmation asks to be typed.
    public static func classifyDropUser(username: String, display: String) -> [ClassifiedOperation] {
        [ClassifiedOperation(effect: .accountDrop, display: display, typedName: username)]
    }

    /// Creating a collection, an index of a search store or a point set.
    public static func classifyCreateCollection(display: String) -> [ClassifiedOperation] {
        [ClassifiedOperation(effect: .schemaChange, display: display)]
    }

    /// True for a delete or an update that names no document: an empty id
    /// or an empty filter matches every document in the collection, the
    /// same risk as a SQL `DELETE` or `UPDATE` without `WHERE`. The drivers
    /// read this to choose between deleting one document and deleting all.
    public static func isUnfiltered(_ change: DataSourceChangeSet) -> Bool {
        switch change {
        case .delete(_, let id):
            return isEmptyDocument(id)
        case .deleteByFilter(_, let filter, _), .updateByFilter(_, let filter, _, _):
            return isEmptyDocument(filter)
        case .insert, .update, .dropCollection, .createIndex, .dropIndex, .renameCollection:
            return false
        }
    }

    /// `.null`, an empty object and an empty string all stand for "no
    /// filter". A `.delete` carries only an id, so an empty id is its
    /// no-filter case.
    private static func isEmptyDocument(_ document: BerryDocument) -> Bool {
        switch document {
        case .null: return true
        case .object(let fields): return fields.isEmpty
        case .string(let text): return text.isEmpty
        default: return false
        }
    }
}
