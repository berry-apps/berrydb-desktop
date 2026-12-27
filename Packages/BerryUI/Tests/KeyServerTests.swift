import BerryCore
import BerryDriverKit
import BerryKeyValueKit
import Foundation
import Testing

@testable import BerryUI

@MainActor
@Suite("Key-value server view")
struct KeyServerTests {
    private let server = FakeKeyChannels()

    private static let info = """
    # Server\r
    redis_version:7.2.4\r
    valkey_version:9.2.2\r
    redis_mode:standalone\r
    run_id:abc\r
    uptime_in_seconds:90061\r
    # Memory\r
    used_memory:1048576\r
    maxmemory:0\r
    maxmemory_policy:noeviction\r
    # Stats\r
    total_commands_processed:1000\r
    keyspace_hits:10\r
    keyspace_misses:10\r
    expired_keys:5\r
    evicted_keys:0\r
    # Replication\r
    role:master\r
    connected_slaves:0\r
    # Keyspace\r
    db10:keys=1,expires=0,avg_ttl=0\r
    db2:keys=12,expires=3,avg_ttl=0\r
    """

    private func info(_ changes: [String: String] = [:]) -> String {
        changes.reduce(Self.info) { text, change in
            text.replacingOccurrences(of: "\(change.key):[^\r]*", with: "\(change.key):\(change.value)", options: .regularExpression)
        }
    }

    private func answerAll() {
        server.answer("INFO", .bytes(KeyValueBytes(info())))
        server.answer("CLIENT LIST", .bytes(KeyValueBytes(
            "id=7 addr=10.0.0.1:5000 laddr=10.0.0.9:6379 name=web idle=3 cmd=client|list user=ann tot-mem=2048\nid=8 addr=10.0.0.2:1 name= idle=0 cmd=NULL\n"
        )))
        server.answer("SLOWLOG GET 256", .list([
            .list([.integer(4), .integer(1_797_000_000), .integer(12_345), .list([.bytes("GET"), .bytes("user:1")]), .bytes("10.0.0.1:5000"), .bytes("web")]),
            .list([.integer(3), .integer(1_796_000_000), .integer(9), .list([.bytes("AUTH"), .bytes("s3cret")]), .bytes("10.0.0.2:1"), .bytes("")]),
        ]))
        server.answer("CONFIG GET slowlog-log-slower-than", .map([.init(key: .bytes("slowlog-log-slower-than"), value: .bytes("10000"))]))
    }

    private func figures(_ text: String, _ rates: KeyServerReading.Rates? = nil) -> [String: String] {
        let all = KeyServerFigure.all(of: KeyServerReading(text, readAt: .now), rates: rates)
        var shown: [String: String] = [:]
        for figure in all {
            let parts: [String?] = [figure.value, figure.detail]
            shown[figure.name] = parts.compactMap { $0 }.joined(separator: "|")
        }
        return shown
    }

    // MARK: Figures

    @Test func theFiguresAreTheOnesOfTheServer() {
        let shown = figures(info())
        #expect(shown["Version"] == "Valkey 9.2.2")
        #expect(shown["Memory"]?.hasSuffix("|no limit") == true)
        #expect(shown["When memory is full"] == "noeviction")
        #expect(shown["Role"] == "Primary|0 replicas")
        #expect(shown["Connected clients"] == nil, "one that is not reported is left out, not zero")
        #expect(shown["Commands"] == nil, "a rate needs two readings")
        let limited = figures(info(["maxmemory": "4194304"]))
        #expect(limited["Memory"]?.contains("|25%") == true)
        let databases = KeyServerReading(info(), readAt: .now).databases
        #expect(databases == [.init(name: "db2", keys: 12, expiring: 3), .init(name: "db10", keys: 1, expiring: 0)])
        #expect(KeyServerReading("redis_version:6.0.1\n", readAt: .now).version == "Redis 6.0.1")
        #expect(figures("").isEmpty)
        #expect(figures(info(), .init(hits: 0.9))["Hit rate"]?.hasPrefix("90%") == true)
        #expect(figures(info(), .init())["Hit rate"]?.hasPrefix("—") == true)
    }

    @Test func aFigureOutOfRangeIsLeftOut() {
        #expect(figures(info(["uptime_in_seconds": "nan", "used_memory": "inf"]))["Running for"] == nil)
        let large = figures(info(["uptime_in_seconds": "1e300", "used_memory": "1e300", "connected_slaves": "1e300"]))
        #expect(large["Version"] == "Valkey 9.2.2" && large["Role"] == "Primary")
        #expect(large["Running for"] == nil && large["Memory"] == nil)
        #expect(figures(info(["maxmemory": "1e300"]))["Memory"]?.contains("|") == false)
        #expect(KeyServerFigure.time(Double(Int.max)) == nil)
    }

    @Test func ratesAreOfTheTimeBetweenTwoReadings() throws {
        let start = Date(timeIntervalSince1970: 0)
        let first = KeyServerReading(info(), readAt: start)
        let later = info(["uptime_in_seconds": "90071", "total_commands_processed": "1500", "keyspace_hits": "19", "keyspace_misses": "11"])
        let rates = try #require(KeyServerReading(later, readAt: start.addingTimeInterval(10)).rates(since: first))
        #expect(rates == .init(commands: 50, hits: 0.9, evicted: 0, expired: 0))
        #expect(first.rates(since: nil) == nil)
    }

    /// A restart, and CONFIG RESETSTAT: the counters begin again.
    @Test func ratesAreNeverNegative() throws {
        let start = Date(timeIntervalSince1970: 0)
        let first = KeyServerReading(info(), readAt: start)
        let restarted = info(["run_id": "def", "uptime_in_seconds": "1", "total_commands_processed": "2"])
        #expect(KeyServerReading(restarted, readAt: start.addingTimeInterval(10)).rates(since: first) == nil)
        let reset = info(["uptime_in_seconds": "90071", "total_commands_processed": "2", "keyspace_hits": "0", "keyspace_misses": "0", "expired_keys": "0"])
        let rates = try #require(KeyServerReading(reset, readAt: start.addingTimeInterval(10)).rates(since: first))
        #expect(rates == .init(commands: nil, hits: nil, evicted: 0, expired: nil))
    }

    /// The start of a long name is the name of another key, or of none.
    @Test func aNameThatTheServerCutIsNoKey() {
        func slow(_ name: String) -> KeySlowCommand? {
            KeySlowCommand(.list([.integer(1), .integer(0), .integer(1), .list([.bytes("GET"), .bytes(KeyValueBytes(name))]), .bytes("h:1"), .bytes("")]))
        }
        let start = String(repeating: "k", count: 128)
        #expect(slow(start)?.key == KeyValueBytes(start))
        #expect(slow(start + "... (7 more bytes)")?.command.hasPrefix("GET ") == true)
        #expect(slow(start + "... (7 more bytes)")?.key == nil)
        #expect(slow("k... (7 more bytes)")?.key == "k... (7 more bytes)", "one as short as this was not cut")
    }

    // MARK: Reading

    private func readAll(_ model: KeyServerModel) async {
        for part in KeyServerModel.Part.allCases {
            model.part = part
            await model.read()
        }
    }

    /// The list of all clients is asked for only where it is shown.
    @Test func eachPartAsksForItsOwn() async {
        answerAll()
        let model = KeyServerModel(database: 0, access: server.access())
        await model.read()
        #expect(server.sent == ["INFO"])
        model.part = .clients
        #expect(model.readAt == nil)
        await model.read()
        #expect(server.sent == ["INFO", "CLIENT LIST"])
        model.part = .slow
        await model.read()
        #expect(server.sent.dropFirst(2) == ["SLOWLOG GET 256", "CONFIG GET slowlog-log-slower-than"])
    }

    @Test func everyPartIsRead() async {
        answerAll()
        let model = KeyServerModel(database: 0, access: server.access())
        await readAll(model)
        #expect(model.problem == nil)
        #expect(model.clients.map(\.name) == ["web", ""])
        #expect(model.clients.first?.command == "client list")
        #expect(model.clients.map(\.memory) == [2048, 0])
        #expect(model.slowCommands.map(\.command) == ["GET user:1", "AUTH ••••••"])
        #expect(model.slowCommands.map(\.key) == ["user:1", nil])
        #expect(model.slowCommands.map(\.client) == ["web", "10.0.0.2:1"])
        #expect(model.slowThreshold == 10_000)
        #expect(server.opened == [0])
    }

    /// As on a managed server, or for a login without the right.
    @Test func aRefusedCommandLeavesTheOthers() async {
        answerAll()
        server.answer("CLIENT LIST", .error("NOPERM no permissions to run the 'client|list' command"))
        server.answer("CONFIG GET slowlog-log-slower-than", .error("ERR unknown command 'CONFIG'"))
        let model = KeyServerModel(database: 0, access: server.access())
        await readAll(model)
        #expect(model.refusals.keys.sorted() == ["CLIENT LIST", "CONFIG GET"])
        #expect(model.reading != nil)
        #expect(model.slowCommands.count == 2)
        #expect(model.slowThreshold == nil)
        #expect(model.problem == nil)
        answerAll()
        await readAll(model)
        #expect(model.refusals.isEmpty)
    }

    /// Lets each pause of the model end by hand.
    private actor Pauses {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var count = 0

        func pause() async {
            count += 1
            await withCheckedContinuation { waiting.append($0) }
        }

        func end() {
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private func reads() -> Int { server.sent.filter { $0 == "INFO" }.count }

    @Test func itReadsOnlyWhileItCanBeSeen() async throws {
        answerAll()
        let pauses = Pauses()
        let model = KeyServerModel(database: 0, access: server.access(), pause: { _ in await pauses.pause() })
        model.appear()
        await model.waitUntilRead()
        #expect(reads() == 1)
        #expect(await pauses.count == 0, "it repeats only once that is turned on")
        model.interval = .fiveSeconds
        try await until("the first pause") { await pauses.count == 1 }
        #expect(reads() == 2)
        await pauses.end()
        try await until("the second pause") { await pauses.count == 2 }
        #expect(reads() == 3)

        // The window is covered or in the Dock.
        model.isAway = true
        await pauses.end()
        await model.waitUntilRead()
        #expect(reads() == 3)
        model.isAway = false
        try await until("it goes on in sight") { await pauses.count == 3 }
        #expect(reads() == 4)

        // Another part of the connection is in front.
        model.disappear()
        await pauses.end()
        await model.waitUntilRead()
        #expect(reads() == 4)
        model.appear()
        try await until("it goes on in front") { await pauses.count == 4 }
        #expect(reads() == 5)

        model.interval = .off
        await pauses.end()
        await model.waitUntilRead()
        #expect(reads() == 5)
        model.close()
    }

    /// Runs while the server answers.
    @MainActor
    private final class Meanwhile {
        var action: @MainActor () -> Void = {}
    }

    @Test func thePartOpenedDuringAReadIsReadToo() async {
        answerAll()
        let meanwhile = Meanwhile()
        var access = server.access()
        let send = access.send
        access.send = { step, channel, authorization in
            meanwhile.action()
            return try await send(step, channel, authorization)
        }
        let model = KeyServerModel(database: 0, access: access)
        meanwhile.action = { model.part = .clients }
        await model.read()
        #expect(server.sent == ["INFO", "CLIENT LIST"])
        #expect(model.clients.count == 2)
        #expect(model.readAt != nil)
    }

    /// Valkey and Redis call the same field differently.
    @Test(arguments: ["redis_mode", "server_mode"])
    func aNodeOfAClusterIsNamed(_ field: String) async {
        server.answer("INFO", .bytes(KeyValueBytes("\(field):cluster\r\ntcp_port:7001\r\n")))
        server.answer("CLUSTER MYID", .bytes("07c37dfeb235213a872192d90877d0cd55635b91"))
        let model = KeyServerModel(database: 0, access: server.access())
        await model.read()
        #expect(model.reading?.isClusterNode == true)
        #expect(model.nodeID == "07c37dfeb235213a872192d90877d0cd55635b91")
        server.answer("INFO", .bytes(KeyValueBytes(info())))
        await model.read()
        #expect(model.reading?.isClusterNode == false)
        #expect(model.nodeID == nil)
    }

    /// Nobody has to press Try Again once the SSH connection is back.
    @Test func theFiguresGoOnAfterALostSSHConnection() async throws {
        answerAll()
        let session = GateTestSessions.reopenableKeyValue()
        let model = KeyServerModel(database: 0, access: server.access(on: session, prompter: nil))
        model.appear()
        await model.waitUntilRead()
        session.live.suspend()
        model.reload()
        await model.waitUntilRead()
        #expect(model.problem == DriverError.notSent(.connectionDown).localizedDescription)
        #expect(server.opened == [0], "nothing is opened while there is no connection")
        try await session.reopen()
        model.goOnAfterLoss()
        await model.waitUntilRead()
        #expect(model.problem == nil)
        #expect(server.opened == [0, 0])
        model.close()
    }

    @Test func aLostConnectionKeepsTheFiguresAndStops() async throws {
        answerAll()
        let pauses = Pauses()
        let model = KeyServerModel(database: 0, access: server.access(), pause: { _ in await pauses.pause() })
        model.interval = .fiveSeconds
        model.appear()
        try await until("the first pause") { await pauses.count == 1 }
        let readAt = model.readAt
        server.fail("INFO", KeyValueConnectionError.lost)
        await pauses.end()
        await model.waitUntilRead()
        #expect(model.problem == L("Connection lost"))
        let time = Date(timeIntervalSince1970: 0)
        #expect(KeyServerView.notice(L("Connection lost"), readAt: time).hasPrefix(L("Connection lost") + ". "))
        #expect(KeyServerView.notice(L("Connection lost"), readAt: nil) == L("Connection lost"))
        #expect(model.reading != nil)
        #expect(model.readAt == readAt)
        #expect(await pauses.count == 1, "it asks no more by itself")
        answerAll()
        model.reload()
        try await until("it goes on") { await pauses.count == 2 }
        #expect(model.problem == nil)
        #expect(server.opened == [0, 0])
        model.close()
        await pauses.end()
    }

    @Test func clearingTheSlowCommandsIsConfirmed() async {
        answerAll()
        let declined = GateTestPrompter(.decline)
        let model = KeyServerModel(database: 0, access: server.access(prompter: declined))
        await model.clearSlowCommands()
        #expect(declined.levels == [.confirm(.clearRecords)])
        #expect(server.sent.isEmpty)
        let approved = KeyServerModel(database: 0, access: server.access(prompter: GateTestPrompter(.approve)))
        await approved.clearSlowCommands()
        #expect(server.sent.first == "SLOWLOG RESET")
        #expect(approved.slowCommands.count == 2, "the list is read again")
    }

    private func until(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("waited in vain until \(what)")
    }
}
