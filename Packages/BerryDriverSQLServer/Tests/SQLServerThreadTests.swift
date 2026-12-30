import BerryDriverKit
import BerryDriverTestKit
import Dispatch
import Testing

@testable import BerryDriverSQLServer

extension SQLServerRuntime {
    fileprivate func queueName() -> String { String(cString: __dispatch_queue_get_label(nil)) }
}

/// `.serialized`: a test that fails here has filled the pool that all tasks
/// share, and the next one would run out of time behind it.
@Suite("SQL Server threads", .serialized)
struct SQLServerThreadTests {
    /// Sign-ins come one after the other, so they cannot fill the pool that
    /// all tasks share, but each would keep a thread of it.
    @Test func aSignInDoesNotRunOnASharedThread() async {
        #expect(await SQLServerRuntime.shared.queueName() == "dev.berrydb.sqlserver.sign-in")
    }

    /// It may have waited behind the sign-ins of others until then.
    @Test func aCancelledSignInReachesNoServer() async throws {
        let stub = try TDSStubServer()
        defer { stub.stop() }
        let attempt = Task {
            try? await Task.sleep(for: hangLimit)
            return try await stub.connect()
        }
        attempt.cancel()
        await #expect(throws: CancellationError.self) { _ = try await attempt.value }
        #expect(stub.connections == 0)
    }

    /// The statements that set a session up come before the connection is
    /// handed out. This server answers none before it has those of all.
    @Test func moreSessionsThanSharedThreadsAreSetUpAtOnce() async throws {
        let gathering = Gathering()
        let stub = try TDSStubServer(script: { batch in
            batch.contains("ANSI_NULLS") && !gathering.arrive() ? .failure : nil
        })
        defer { stub.stop() }
        try await within {
            let connections = try await withThrowingTaskGroup(of: SQLServerConnection.self) { group in
                for _ in 0..<Gathering.crowd { group.addTask { try await stub.connect() } }
                return try await group.reduce(into: [SQLServerConnection]()) { $0.append($1) }
            }
            for connection in connections { await connection.close() }
        }
        #expect(gathering.hasMet == true)
    }

    /// DB-Library blocks the thread that sent a statement until the server
    /// answers. This server answers none before it has them all.
    @Test func moreStatementsThanSharedThreadsWaitForTheServer() async throws {
        let gathering = Gathering()
        let stub = try TDSStubServer(script: { batch in
            guard batch.contains("berry_wait") else { return nil }
            return gathering.arrive() ? .rows([[.int(1)]]) : .failure
        })
        defer { stub.stop() }
        try await within {
            var connections: [SQLServerConnection] = []
            for _ in 0..<Gathering.crowd { connections.append(try await stub.connect()) }
            let answers = try await withThrowingTaskGroup(of: [[BerryValue]].self) { group in
                for connection in connections { group.addTask { try await rows("SELECT 1 AS berry_wait", on: connection) } }
                return try await group.reduce(into: 0) { $0 += $1.count }
            }
            #expect(answers == Gathering.crowd)
            for connection in connections { await connection.close() }
        }
    }
}
