import BerryDriverKit
import Foundation

/// Classifies writes to a key-value store. Deciding whether to ask is left
/// to the protection policy that SQL statements go through, so this type
/// knows nothing about production.
public enum KeyValueDangerGuard {
    /// What `change` does, with `display` as the command a confirmation
    /// shows for it.
    ///
    /// Deleting a key removes the whole value, and an expiry removes it once
    /// the time is up, so both count as dropping the key and a typed
    /// confirmation asks for its name. Removing one field, element or member
    /// is a delete that names what it removes; every other write stores a
    /// value.
    public static func classify(_ change: KeyValueChangeSet, display: String) -> [ClassifiedOperation] {
        let effect: WriteEffect
        var typedName: String?
        switch change {
        case .delete(let key), .expire(let key, _), .expireAt(let key, _):
            effect = .schemaDrop(.drop)
            typedName = key.display
        case .hashFieldDelete, .listRemove, .setRemove, .sortedSetRemove:
            effect = .dataWrite(.delete, hasTopLevelWhere: true)
        case .stringReplace, .hashFieldReplace, .sortedSetScore, .persist:
            effect = .dataWrite(.update, hasTopLevelWhere: true)
        case .create, .hashFieldSet, .listPush, .setAdd, .sortedSetAdd, .streamAdd:
            effect = .dataWrite(.insert, hasTopLevelWhere: true)
        }
        return [ClassifiedOperation(effect: effect, display: display, typedName: typedName)]
    }
}
