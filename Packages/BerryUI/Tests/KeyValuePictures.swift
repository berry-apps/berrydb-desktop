import BerryKeyValueKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// The states of the key browser, for a person to look at.
@MainActor
@Suite("Key-value pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct KeyValuePictures {
    private static let wide = CGSize(width: 900, height: 560)
    private static let narrow = CGSize(width: 320, height: 480)

    private let store = FakeKeyValueStore()

    private func detail(_ name: String, _ model: KeyValueDetailModel, canWrite: Bool = true) async throws {
        for (suffix, size) in [("wide", Self.wide), ("narrow", Self.narrow)] {
            try await ViewSnapshot.write("redis-\(name)-\(suffix)", size: size, KeyValueDetailView(model: model, canWrite: canWrite))
        }
    }

    private func string(_ text: String, timeLeft: TimeInterval? = nil) -> KeyValuePage {
        KeyValuePage(value: .string(KeyValueBytes(text)), total: text.utf8.count, timeLeft: timeLeft)
    }

    @Test func strings() async throws {
        store.pages = [
            "session:42": [string(#"{"user":"ann","roles":["admin","editor"],"visits":12,"active":true}"#, timeLeft: 4000)],
            "note": [string("one\ntwo")],
            "image:7": [KeyValuePage(value: .string(KeyValueBytes(Data((0..<200).map { UInt8($0) }))), total: 200)],
            "log": [KeyValuePage(value: .string("first lines\nof a long text"), total: 5_300_000, next: "1")],
            "gone": [string("old", timeLeft: 1)],
        ]
        let json = await store.open("session:42")
        json.json.text = json.json.text.replacingOccurrences(of: "12", with: "13")
        try await detail("json", json)
        json.json.text += ","
        try await detail("json-broken", json)

        let note = await store.open("note")
        note.text = "one\ntwo\nthree"
        store.refusal = KeyValueWriteError.valueChanged(now: "somebody else's text")
        await note.save()
        try await detail("conflict", note)

        try await detail("bytes", await store.open("image:7"))
        try await detail("long", await store.open("log"))

        var now = Date(timeIntervalSinceNow: -10)
        let gone = await store.open("gone", now: { now })
        gone.text = "typed"
        store.pages["gone"] = nil
        now = .now
        await gone.timeIsUp()
        try await detail("expired", gone)
    }

    @Test func collections() async throws {
        let fields = (0..<30).map { KeyValueField(name: "field:\($0)", value: KeyValueBytes("value of number \($0)")) }
        store.pages = [
            "h": [KeyValuePage(value: .hash(fields + [KeyValueField(name: "raw", value: KeyValueBytes(Data([0xFF, 0])))]),
                               total: 100_000, next: "1")],
            "z": [KeyValuePage(value: .sortedSet([SortedSetMember(member: "ann", score: 12), SortedSetMember(member: "bob", score: 7.5)]), total: 2)],
            "x": [KeyValuePage(value: .stream([KeyValueStreamEntry(id: "1797000000-0", fields: Array(fields.prefix(2)))]), total: 1)],
            "l": [KeyValuePage(value: .list(["first", "second"]), total: 2)],
        ]
        let hash = await store.open("h")
        hash.beginEditing(hash.rows[1])
        hash.edit?.text = "another value"
        try await detail("hash", hash)
        let ranks = await store.open("z")
        ranks.beginEditing(ranks.rows[0])
        ranks.edit?.text = "13"
        try await detail("zset", ranks)
        try await detail("stream", await store.open("x"))
        try await detail("list-read-only", await store.open("l"), canWrite: false)
    }

    @Test func expiry() async throws {
        store.pages["k"] = [string("v", timeLeft: 90_000)]
        let model = await store.open("k")
        try await ViewSnapshot.write("redis-expiry", size: CGSize(width: 320, height: 220), KeyValueExpiryEditor(model: model) {})
    }

    @Test func tree() async throws {
        let keys = (0..<40).flatMap { ["user:\($0)", "user:\($0):cart", "session:\($0 * 37)"] } + ["plain", "a::b"]
        store.scans = [KeyValueScanPage(
            entries: keys.map { KeyValueEntry(key: KeyValueBytes($0), type: $0.hasSuffix("cart") ? .hash : .string) }
                + (0..<400).map { KeyValueEntry(key: "z:\($0)", type: .set) },
            nextCursor: "1"
        )]
        store.pages["user:1"] = [string("ann")]
        let model = KeyBrowserModel(
            capabilities: .init(write: true, numberedDatabases: true), database: 0,
            settings: .init(profileID: nil, defaults: .standard), access: store.access
        )
        await model.startScan()
        for folder in ["user:", "user:1:", "a:"] as [KeyValueBytes] { await model.setOpen(folder, true) }
        model.select(.folder("user:"))
        await model.measure(.folder("user:"))
        for (suffix, size) in [("wide", Self.wide), ("narrow", CGSize(width: 480, height: 480))] {
            try await ViewSnapshot.write("redis-tree-\(suffix)", size: size, KeyValueBrowserView(model: model))
        }
        await model.setTree(false)
        model.select(.key("user:1"))
        try await ViewSnapshot.write("redis-list", size: Self.wide, KeyValueBrowserView(model: model))
    }

    @Test func console() async throws {
        let answers = FakeKeyChannels()
        answers.answer("KEYS user:*", .list([.bytes("user:1"), .bytes("user:2"), .bytes("user:1:cart")]))
        answers.answer("HGETALL user:1", .map([.init(key: .bytes("name"), value: .bytes("ann")), .init(key: .bytes("mail"), value: .bytes(""))]))
        answers.answer("GET none", .null)
        answers.answer("INCR user:1", .error("WRONGTYPE Operation against a key holding the wrong kind of value"))
        answers.answer("LRANGE jobs 0 -1", .list((0..<100_000).map { .integer($0) }))
        let model = KeyConsoleModel(database: 0, access: answers.access())
        for text in ["LRANGE jobs 0 -1", "KEYS user:*", "HGETALL user:1\nGET none", "INCR user:1\nGET user:2\nDEL user:3"] {
            model.input = text
            model.run()
            await model.waitUntilDone()
        }
        model.input = "zadd scores "
        let view = KeyConsoleView(model: model, listDatabase: 3, onOpenKey: { _ in })
        for (suffix, size) in [("wide", Self.wide), ("narrow", CGSize(width: 480, height: 480))] {
            try await ViewSnapshot.write("redis-console-\(suffix)", size: size, view)
        }
        model.input = "cl"
        try await ViewSnapshot.write("redis-console-names", size: Self.wide, view)
    }

    @Test func server() async throws {
        let answers = FakeKeyChannels()
        answers.answer("INFO", .bytes("""
        valkey_version:9.2.2
        run_id:a
        uptime_in_seconds:900610
        used_memory:104857600
        maxmemory:419430400
        maxmemory_policy:allkeys-lru
        total_commands_processed:120000
        keyspace_hits:900
        keyspace_misses:100
        evicted_keys:7
        expired_keys:120
        connected_clients:12
        maxclients:10000
        role:slave
        master_host:10.0.0.5
        master_port:6379
        master_link_status:up
        db0:keys=120000,expires=300,avg_ttl=0
        db3:keys=7,expires=0,avg_ttl=0
        """))
        answers.answer("CLIENT LIST", .bytes(KeyValueBytes((1...12).map {
            "id=\($0) addr=10.0.0.\($0):50\($0) name=worker-\($0) idle=\($0 * 40) cmd=get user=default tot-mem=\($0 * 2048)"
        }.joined(separator: "\n"))))
        answers.answer("SLOWLOG GET 256", .list((0..<9).map { index in
            .list([.integer(index), .integer(1_797_000_000 + index * 60), .integer(12_345 * (index + 1)),
                   .list([.bytes("HGETALL"), .bytes(KeyValueBytes("user:\(index):cart"))]), .bytes("10.0.0.1:5000"), .bytes("web")])
        }))
        answers.answer("CONFIG GET slowlog-log-slower-than", .error("NOPERM User ann has no permissions to run the 'config|get' command"))
        var now = Date(timeIntervalSinceNow: -10)
        let model = KeyServerModel(database: 0, access: answers.access(), now: { now })
        model.refreshesItself = false
        await model.read()
        now = .now
        for part in [KeyServerView.Part.overview, .clients, .slow] {
            for (suffix, size) in [("wide", Self.wide), ("narrow", CGSize(width: 480, height: 480)), ("least", Self.narrow)] {
                try await ViewSnapshot.write("redis-server-\(part)-\(suffix)", size: size, KeyServerView(model: model, part: part) { _ in })
            }
        }
    }
}
