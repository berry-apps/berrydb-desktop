import BerryKeyValueKit
import Foundation

/// What INFO answered, by the names it uses:
/// https://redis.io/docs/latest/commands/info/
struct KeyServerReading: Equatable {
    struct Database: Equatable, Identifiable {
        let name: String
        let keys: Int
        let expiring: Int?
        var id: String { name }
    }

    let readAt: Date
    let values: [String: String]

    init(_ text: String, readAt: Date) {
        self.readAt = readAt
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            values[String(line[..<colon])] = String(line[line.index(after: colon)...])
        }
        self.values = values
    }

    func number(_ name: String) -> Double? { values[name].flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }

    /// Valkey 9.0 reports the mode as `server_mode` unless it is set to pass
    /// for Redis; Valkey 7.2 and Redis report it as `redis_mode` (`server.c`
    /// of Valkey 7.2.4 and 9.0.0 and of Redis 6.0.0, read and not tried).
    var isClusterNode: Bool { (values["server_mode"] ?? values["redis_mode"]) == "cluster" }

    /// `Valkey 9.2.2` or `Redis 7.4.0`. Valkey names the Redis version it is
    /// compatible with beside its own.
    var version: String? {
        if let version = values["valkey_version"] { return "Valkey " + version }
        return values["redis_version"].map { "Redis " + $0 }
    }

    /// `db0:keys=12,expires=3,avg_ttl=0`
    var databases: [Database] {
        values.compactMap { name, text -> Database? in
            guard name.hasPrefix("db"), Int(name.dropFirst(2)) != nil else { return nil }
            var numbers: [String: Int] = [:]
            for part in text.split(separator: ",") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { numbers[String(pair[0])] = Int(pair[1]) }
            }
            return numbers["keys"].map { Database(name: name, keys: $0, expiring: numbers["expires"]) }
        }
        .sorted { (Int($0.name.dropFirst(2)) ?? 0) < (Int($1.name.dropFirst(2)) ?? 0) }
    }

    /// What happened from one reading to the next.
    struct Rates: Equatable {
        var commands: Double?
        /// Of the keys that were asked for, how many were there.
        var hits: Double?
        var evicted: Double?
        var expired: Double?
    }

    /// Nil without an earlier reading of the same run of the server. The
    /// counters begin again when it restarts, and with CONFIG RESETSTAT.
    func rates(since earlier: KeyServerReading?) -> Rates? {
        guard let earlier, values["run_id"] == earlier.values["run_id"],
              let uptime = number("uptime_in_seconds"), let before = earlier.number("uptime_in_seconds"), uptime >= before
        else { return nil }
        let time = readAt.timeIntervalSince(earlier.readAt)
        guard time > 0 else { return nil }
        func growth(_ name: String) -> Double? {
            guard let now = number(name), let then = earlier.number(name), now >= then else { return nil }
            return now - then
        }
        var rates = Rates()
        rates.commands = growth("total_commands_processed").map { $0 / time }
        rates.evicted = growth("evicted_keys").map { $0 / time }
        rates.expired = growth("expired_keys").map { $0 / time }
        if let hits = growth("keyspace_hits"), let misses = growth("keyspace_misses"), hits + misses > 0 {
            rates.hits = hits / (hits + misses)
        }
        return rates
    }
}

/// One line of CLIENT LIST: https://redis.io/docs/latest/commands/client-list/
struct KeyServerClient: Identifiable, Equatable {
    let id: Int
    let name: String
    let address: String
    let user: String
    let command: String
    let idle: Int
    /// Zero where the server does not say, which was before Redis 6.2.
    let memory: Int

    static func list(in text: String) -> [KeyServerClient] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            var values: [Substring: String] = [:]
            for part in line.split(separator: " ") {
                guard let mark = part.firstIndex(of: "=") else { continue }
                values[part[..<mark]] = String(part[part.index(after: mark)...])
            }
            guard let id = values["id"].flatMap(Int.init) else { return nil }
            return KeyServerClient(
                id: id, name: values["name"] ?? "", address: values["addr"] ?? "", user: values["user"] ?? "",
                command: values["cmd"].map { $0 == "NULL" ? "" : $0.replacingOccurrences(of: "|", with: " ") } ?? "",
                idle: values["idle"].flatMap(Int.init) ?? 0, memory: values["tot-mem"].flatMap(Int.init) ?? 0
            )
        }
    }
}

/// One entry of SLOWLOG GET: https://redis.io/docs/latest/commands/slowlog-get/
struct KeySlowCommand: Identifiable, Equatable {
    let id: Int
    let at: Date
    let microseconds: Int
    /// Without passwords.
    let command: String
    /// The first argument of a command that takes a key there; nil when the
    /// server did not record all of it.
    let key: KeyValueBytes?
    let client: String

    init?(_ reply: KeyValueReply) {
        let parts = reply.items
        guard parts.count >= 4, let id = parts[0].integer, let time = parts[1].number, let microseconds = parts[2].integer else { return nil }
        self.id = id
        at = Date(timeIntervalSince1970: time)
        self.microseconds = microseconds
        let command = KeyValueCommand(parts[3].items.compactMap(\.bytes))
        self.command = command.display
        let takesKey = command.info?.syntax.split(separator: " ").first == "key"
        let first = command.arguments.dropFirst().first
        key = takesKey && first.map(Self.isCut) == false ? first : nil
        client = parts.count > 5 ? [parts[5].text, parts[4].text].compactMap { $0 }.first { !$0.isEmpty } ?? "" : ""
    }

    /// The server records 128 bytes of an argument and behind them how many
    /// more there were (read in `slowlog.c` of Redis 6.0.0 and Valkey 7.2.4
    /// and in `commandlog.c` of Valkey 9.0.0).
    private static func isCut(_ argument: KeyValueBytes) -> Bool {
        guard argument.data.count > 128, let end = KeyValueBytes(Data(argument.data.dropFirst(128))).text else { return false }
        return end.hasPrefix("... (") && end.hasSuffix(" more bytes)")
    }
}
