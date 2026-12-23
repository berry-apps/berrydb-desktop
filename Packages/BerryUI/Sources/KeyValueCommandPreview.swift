import BerryKeyValueKit

/// Renders a `KeyValueChangeSet` as the literal `redis-cli`-style command it
/// maps to — always shown to the user before a write runs (mirrors
/// `DataSourceCommandPreview.render`).
enum KeyValueCommandPreview {
    static func render(_ change: KeyValueChangeSet) -> String {
        switch change {
        case .create(let key, let value, let ttl):
            var command = "SET \(key) \(value) NX"
            if let ttl { command += " EX \(Int(ttl))" }
            return command
        case .delete(let key):
            return "DEL \(key)"
        case .expire(let key, let ttl):
            return "EXPIRE \(key) \(Int(ttl))"
        case .hashFieldSet(let key, let field, let value):
            return "HSET \(key) \(field) \(value)"
        case .hashFieldDelete(let key, let field):
            return "HDEL \(key) \(field)"
        case .listPush(let key, let value, let end):
            return "\(end == .head ? "LPUSH" : "RPUSH") \(key) \(value)"
        case .listRemove(let key, let index, let value):
            // The mark is made up when the commands are sent.
            return """
            # \(key)[\(index)] = \(value)
            MULTI
            LSET \(key) \(index) <mark>
            LREM \(key) 1 <mark>
            EXEC
            """
        case .setAdd(let key, let member):
            return "SADD \(key) \(member)"
        case .setRemove(let key, let member):
            return "SREM \(key) \(member)"
        case .sortedSetAdd(let key, let member, let score):
            return "ZADD \(key) \(score) \(member)"
        case .sortedSetRemove(let key, let member):
            return "ZREM \(key) \(member)"
        case .streamAdd(let key, let field, let value):
            return "XADD \(key) * \(field) \(value)"
        }
    }
}
