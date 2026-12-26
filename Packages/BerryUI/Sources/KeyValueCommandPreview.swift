import BerryKeyValueKit
import Foundation

/// Renders a `KeyValueChangeSet` as the literal `redis-cli`-style command it
/// maps to, always shown to the user before a write runs (mirrors
/// `DataSourceCommandPreview.render`).
enum KeyValueCommandPreview {
    /// A value of megabytes is shown by its start and its size.
    private static let shownBytes = 1000

    static func render(_ change: KeyValueChangeSet) -> String {
        func command(_ parts: KeyValueBytes...) -> String { parts.map { $0.quoted(upTo: shownBytes) }.joined(separator: " ") }
        switch change {
        case .create(let key, let value, let ttl):
            return command("SET", key, value, "NX") + (ttl.map { " EX \(Int($0))" } ?? "")
        case .stringReplace(let key, let value, _):
            return command("SET", key, value, "XX", "KEEPTTL")
        case .delete(let key):
            return command("DEL", key)
        case .expire(let key, let ttl):
            return command("EXPIRE", key, "\(Int(ttl))")
        case .expireAt(let key, let date):
            let moment = date.formatted(date: .abbreviated, time: .standard)
            return command("EXPIREAT", key, "\(Int(date.timeIntervalSince1970))") + "\n# \(moment)"
        case .persist(let key):
            return command("PERSIST", key)
        case .hashFieldSet(let key, let field, let value):
            return command("HSETNX", key, field, value)
        case .hashFieldReplace(let key, let field, let value, _):
            // Whether the field has an expiry is known only when the value is
            // written.
            return """
            \(command("HSET", key, field, value))
            # \(command("HPEXPIREAT", key)) <expiry> FIELDS 1 \(command(field)), if the field has an expiry
            """
        case .hashFieldDelete(let key, let field):
            return command("HDEL", key, field)
        case .listPush(let key, let value, let end):
            return command(end == .head ? "LPUSHX" : "RPUSHX", key, value)
        case .listRemove(let key, let index, let value):
            // The mark is made up when the commands are sent.
            return """
            # \(key.quoted)[\(index)] = \(value.quoted(upTo: shownBytes))
            MULTI
            LSET \(key.quoted) \(index) <mark>
            LREM \(key.quoted) 1 <mark>
            EXEC
            """
        case .setAdd(let key, let member):
            return command("SADD", key, member)
        case .setRemove(let key, let member):
            return command("SREM", key, member)
        case .sortedSetAdd(let key, let member, let score):
            return command("ZADD", key, "NX", "\(score)", member)
        case .sortedSetScore(let key, let member, let score, _):
            return command("ZADD", key, "XX", "\(score)", member)
        case .sortedSetRemove(let key, let member):
            return command("ZREM", key, member)
        case .streamAdd(let key, let field, let value):
            return command("XADD", key, "NOMKSTREAM", "*", field, value)
        }
    }
}
