import BerryKeyValueKit
import Foundation
import Testing

@testable import BerryUI

@Suite("KeyValueCommandPreview")
struct KeyValueCommandPreviewTests {
    @Test func setWithNoTTL() {
        #expect(KeyValueCommandPreview.render(.create(key: "foo", value: "bar", ttl: nil)) == "SET foo bar NX")
    }

    @Test func setWithTTLAppendsEX() {
        #expect(KeyValueCommandPreview.render(.create(key: "foo", value: "bar", ttl: 120)) == "SET foo bar NX EX 120")
    }

    @Test func delete() {
        #expect(KeyValueCommandPreview.render(.delete(key: "foo")) == "DEL foo")
    }

    @Test func expire() {
        #expect(KeyValueCommandPreview.render(.expire(key: "foo", ttl: 60)) == "EXPIRE foo 60")
    }

    @Test func hashFieldSet() {
        #expect(KeyValueCommandPreview.render(.hashFieldSet(key: "h", field: "f", value: "v")) == "HSETNX h f v")
    }

    @Test func hashFieldDelete() {
        #expect(KeyValueCommandPreview.render(.hashFieldDelete(key: "h", field: "f")) == "HDEL h f")
    }

    @Test func listPushToTail() {
        #expect(KeyValueCommandPreview.render(.listPush(key: "l", value: "v", end: .tail)) == "RPUSHX l v")
    }

    @Test func listPushToHead() {
        #expect(KeyValueCommandPreview.render(.listPush(key: "l", value: "v", end: .head)) == "LPUSHX l v")
    }

    @Test func listRemove() {
        #expect(KeyValueCommandPreview.render(.listRemove(key: "l", index: 2, value: "v")) == """
        # l[2] = v
        MULTI
        LSET l 2 <mark>
        LREM l 1 <mark>
        EXEC
        """)
    }

    @Test func setAdd() {
        #expect(KeyValueCommandPreview.render(.setAdd(key: "s", member: "m")) == "SADD s m")
    }

    @Test func setRemove() {
        #expect(KeyValueCommandPreview.render(.setRemove(key: "s", member: "m")) == "SREM s m")
    }

    @Test func sortedSetAdd() {
        #expect(KeyValueCommandPreview.render(.sortedSetAdd(key: "z", member: "m", score: 1.5)) == "ZADD z NX 1.5 m")
    }

    @Test func sortedSetRemove() {
        #expect(KeyValueCommandPreview.render(.sortedSetRemove(key: "z", member: "m")) == "ZREM z m")
    }

    @Test func streamAdd() {
        #expect(KeyValueCommandPreview.render(.streamAdd(key: "st", field: "f", value: "v")) == "XADD st NOMKSTREAM * f v")
    }

    @Test(arguments: [
        (KeyValueChangeSet.stringReplace(key: "k", value: "a b", expected: "a"), #"SET k "a b" XX KEEPTTL"#),
        (
            .hashFieldReplace(key: "h", field: "f", value: "", expected: "a"),
            "HSET h f \"\"\n# HPEXPIREAT h <expiry> FIELDS 1 f, if the field has an expiry"
        ),
        (.sortedSetScore(key: "z", member: "m", score: 2, expected: 1), "ZADD z XX 2.0 m"),
        (.persist(key: "k"), "PERSIST k"),
    ])
    func aChangeOfWhatIsThere(_ change: KeyValueChangeSet, _ command: String) {
        #expect(KeyValueCommandPreview.render(change) == command)
    }

    /// The number alone says nothing to a person.
    @Test func aMomentIsAlsoWrittenAsADate() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let lines = KeyValueCommandPreview.render(.expireAt(key: "k", date: date)).split(separator: "\n").map(String.init)
        #expect(lines == ["EXPIREAT k 1800000000", "# " + date.formatted(date: .abbreviated, time: .standard)])
    }

    @Test func aNameWithSpacesAndBytesThatAreNoTextIsQuoted() {
        let key = KeyValueBytes(Data([0x6B, 0x20, 0xFF, 0x22]))
        #expect(KeyValueCommandPreview.render(.delete(key: key)) == #"DEL "k \xff\"""#)
    }

    @Test func aLongValueIsCut() {
        let command = KeyValueCommandPreview.render(.setAdd(key: "s", member: KeyValueBytes(String(repeating: "é", count: 5000))))
        #expect(command.hasSuffix("é… (10000 bytes)"))
        #expect(command.utf8.count < 1100)
    }
}
