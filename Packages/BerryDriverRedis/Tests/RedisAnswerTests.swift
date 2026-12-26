import BerryKeyValueKit
import Testing

@testable import BerryDriverRedis

/// What the driver makes of single answers, without a server.
@Suite("Redis answers")
struct RedisAnswerTests {
    @Test func aTypeOfAModuleKeepsItsName() {
        guard #available(macOS 15, *) else { return }
        #expect(RedisConnection.keyType(named: "zset") == .sortedSet)
        #expect(RedisConnection.keyType(named: "ReJSON-RL") == .other("ReJSON-RL"))
        #expect(RedisConnection.keyType(named: "none") == KeyValueType.none)
        #expect(RedisConnection.keyType(named: nil) == KeyValueType.none)
    }

    /// Only a server that does not know the command has no expiry for fields.
    @Test(arguments: [
        ("ERR unknown command 'HPEXPIRETIME', with args beginning with: 'h' 'FIELDS' '1' 'f' ", true),
        ("ERR unknown command `HPEXPIRETIME`, with args beginning with: `h`, `FIELDS`, `1`, `f`, ", true),
        ("NOPERM User ann has no permissions to run the 'hpexpiretime' command", false),
        ("LOADING Redis is loading the dataset in memory", false),
        (nil, false),
    ] as [(String?, Bool)])
    func onlyAnUnknownCommandMeansThatThereIsNoExpiry(_ message: String?, _ isUnknown: Bool) {
        guard #available(macOS 15, *) else { return }
        #expect(RedisConnection.isUnknownCommand(message) == isUnknown)
    }
}
