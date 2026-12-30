import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Synchronization
import Testing

@testable import BerryCore

/// One statement at a time for each server.
@Suite("Turns of a server", .timeLimit(.minutes(5)))
struct ServerTurnsTests {
    /// What ran, in order.
    private final class Record: Sendable {
        private let entries = Mutex<[String]>([])
        var all: [String] { entries.withLock { $0 } }
        func add(_ entry: String) { entries.withLock { $0.append(entry) } }
    }

    private func server(
        _ host: String?, port: Int? = nil, driver: DriverID = .postgres, database: String? = nil, filePath: String? = nil,
        ssh: String? = nil, configHost: String? = nil
    ) -> ServerPlace {
        ServerPlace(ConnectionConfig(
            driver: driver, name: "turns", filePath: filePath, host: host, port: port, database: database,
            ssh: ssh.map { SSHConfig(host: $0, username: "app", configHost: configHost) }
        ))
    }

    @Test func twoWindowsOnOneServerTakeTurns() async throws {
        let turns = ServerTurns(), record = Record(), held = HeldStatement()
        let shop = server("db.example.com", database: "shop"), other = server("DB.example.com", port: 5432, database: "other")

        let first = Task {
            try await turns.take(on: shop) {
                record.add("first")
                await held.hold("")
                record.add("first over")
            }
        }
        try await until { record.all == ["first"] }
        let second = Task { try await turns.take(on: other) { record.add("second") } }
        try await until { await turns.waiting(on: shop) == 1 }
        // Another server waits for neither.
        try await turns.take(on: server("db2.example.com")) { record.add("elsewhere") }
        held.release()
        try await first.value
        try await second.value

        #expect(record.all == ["first", "elsewhere", "first over", "second"])
        #expect(await turns.serversInUse == 0)
    }

    /// Both dial a port of this Mac.
    @Test func twoTunnelsAreTwoServers() {
        #expect(server("localhost", ssh: "one.example.com") != server("localhost", ssh: "two.example.com"))
        #expect(server("localhost", ssh: "one.example.com") != server("localhost"))
        #expect(server(nil, ssh: "", configHost: "one") != server(nil, ssh: "", configHost: "two"))
        // The server on the SSH server itself is the one that others reach
        // by its name.
        #expect(server("127.0.0.1", ssh: "db.example.com") == server("db.example.com"))
        // One server behind two SSH servers.
        #expect(server("db.internal", ssh: "one.example.com") == server("db.internal", ssh: "two.example.com"))
    }

    @Test func aServerIsKnownByItsHostAndPort() {
        #expect(server("localhost") == server("127.0.0.1", port: 5432))
        #expect(server("[::1]") == server("localhost"))
        #expect(server("db.example.com") != server("db.example.com", port: 5433))
        #expect(server("libsql://db.example.com", driver: .libsql) == server("https://db.example.com:443", driver: .libsql))
        #expect(server(nil, driver: .sqlite, filePath: "/tmp/a.db") != server(nil, driver: .sqlite, filePath: "/tmp/b.db"))
        #expect(server(nil, driver: .sqlite, filePath: "/tmp/x/../a.db") == server(nil, driver: .sqlite, filePath: "/tmp/a.db"))
    }

    @Test func aCancelledWaiterLeavesTheLine() async throws {
        let turns = ServerTurns(), record = Record(), held = HeldStatement(), place = server("db.example.com")
        let first = Task { try await turns.take(on: place) { await held.hold("") } }
        try await until { await turns.serversInUse == 1 }
        let second = Task { try await turns.take(on: place) { record.add("second") } }
        try await until { await turns.waiting(on: place) == 1 }

        second.cancel()

        await #expect(throws: (any Error).self) { try await second.value }
        #expect(await turns.waiting(on: place) == 0)
        held.release()
        try await first.value
        try await turns.take(on: place) { record.add("third") }
        #expect(record.all == ["third"])
    }

    @Test func aStatementThatFailsGivesTheTurnBack() async throws {
        let turns = ServerTurns(), place = server("db.example.com")

        await #expect(throws: DriverError.self) { try await turns.take(on: place) { throw DriverError.notConnected } }

        #expect(await turns.serversInUse == 0)
        #expect(try await within { try await turns.take(on: place) { 1 } } == 1)
    }
}
