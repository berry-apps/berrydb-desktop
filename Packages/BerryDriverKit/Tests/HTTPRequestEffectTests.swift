import BerryDriverTestKit
import Foundation
import os
import Testing

@testable import BerryDriverKit

@Suite("HTTP requests without an answer")
struct HTTPRequestEffectTests {
    private func post(to server: LoopbackHTTPStub, _ path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        return request
    }

    /// For attempts that a test answers itself.
    private func request(timeLimit: TimeInterval) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1/")!)
        request.timeoutInterval = timeLimit
        return request
    }

    /// Two requests at once leave two open connections, both idle for as
    /// long as each other.
    @Test("The second request does not take another idle connection")
    func secondRequestLeavesThePool() async throws {
        let bothArrived = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTPStub { request in
            guard request.line.contains("/warm") else { return request.turn == 1 ? .answer("{}") : .close }
            // Holds the first answer back until the second request is there.
            if request.connection == 2 { bothArrived.signal() } else { bothArrived.wait() }
            return .answer("{}")
        }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let session = HTTPDriverSession(session: urlSession)
        let warm = post(to: server, "warm"), search = post(to: server, "search")
        try await within {
            async let first = session.data(for: warm)
            async let second = session.data(for: warm)
            _ = try await (first, second)
        }

        _ = try await within { try await session.data(for: search, effect: .reads) }

        #expect(server.requests(to: "/search").count == 2)
        #expect(server.requests(to: "/search").last?.connection == 3)
    }

    @Test("Both requests share one time limit")
    func timeLimitIsShared() async throws {
        // Longer than a task ever waits for its turn on a busy computer: no
        // second request is sent once the time is used up.
        let request = self.request(timeLimit: 3_600)
        let limits = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])

        await #expect(throws: DriverError.self) {
            _ = try await HTTPRequestEffect.reads.send(request) { request, _ in
                limits.withLock { $0.append(request.timeoutInterval) }
                try await Task.sleep(nanoseconds: 50_000_000)
                throw URLError(.networkConnectionLost)
            }
        }

        let sent = limits.withLock { $0 }
        try #require(sent.count == 2)
        #expect(sent[0] == 3_600)
        #expect(sent[1] <= 3_599.95)
    }

    @Test("A request whose time is used up is not sent again")
    func noTimeLeft() async throws {
        let request = self.request(timeLimit: 0.01)
        let count = OSAllocatedUnfairLock(initialState: 0)

        await #expect(throws: DriverError.self) {
            _ = try await HTTPRequestEffect.reads.send(request) { _, _ in
                count.withLock { $0 += 1 }
                try await Task.sleep(nanoseconds: 50_000_000)
                throw URLError(.networkConnectionLost)
            }
        }

        #expect(count.withLock { $0 } == 1)
    }

    @Test("A server that answered with an error of its own is not called lost")
    func answeredIsNotLost() {
        let (answered, lost) = (DriverError.writeOutcomeUnknownAfterServerError, DriverError.writeOutcomeUnknown)
        #expect(answered.isWriteOutcomeUnknown && answered.isAnsweredWithUnknownOutcome)
        #expect(answered.localizedDescription.hasPrefix("The server reported an error of its own"))
        #expect(lost.isWriteOutcomeUnknown && !lost.isAnsweredWithUnknownOutcome)
        #expect(lost.localizedDescription.hasPrefix("Connection lost: The server did not answer"))
        #expect(!DriverError.connectionLost("closed").isWriteOutcomeUnknown)
    }

    @Test("The message for an unknown outcome is translated", arguments: [
        DriverError.writeOutcomeUnknown, .writeOutcomeUnknownAfterServerError,
    ])
    func messageIsTranslated(error: DriverError) throws {
        guard case .connectionLost(let english) = error else {
            Issue.record("expected connectionLost")
            return
        }
        let path = try #require(driverKitModuleBundle.path(forResource: "vi", ofType: "lproj"))
        let vietnamese = try #require(Bundle(path: path)).localizedString(forKey: english, value: nil, table: nil)
        #expect(vietnamese.contains("không biết"))
    }

    /// What a request ends with, by the errors its attempts fail with.
    @Test("Only a write that may have arrived is reported as unknown", arguments: [
        (HTTPRequestEffect.writes, [URLError.Code.networkConnectionLost], true),
        (.writes, [.timedOut], true),
        (.writes, [.cannotParseResponse], true),
        (.writes, [.cannotConnectToHost], false),
        (.writes, [.secureConnectionFailed], false),
        (.writesTheSame, [.networkConnectionLost, .cannotConnectToHost], true),
        (.reads, [.networkConnectionLost, .networkConnectionLost], false),
        (.undoneWhenLost, [.networkConnectionLost], false),
    ])
    func outcome(effect: HTTPRequestEffect, failures: [URLError.Code], isUnknown: Bool) async throws {
        let left = OSAllocatedUnfairLock(initialState: failures)
        do {
            _ = try await effect.send(request(timeLimit: 60)) { _, _ in
                throw URLError(left.withLock { $0.removeFirst() })
            }
            Issue.record("expected an error")
        } catch let error as DriverError {
            #expect(error.isWriteOutcomeUnknown == isUnknown)
        }
        #expect(left.withLock { $0 }.isEmpty)
    }

    /// A refusal of the second request can be about what the first one did:
    /// Elasticsearch answers 409 while the first is still being carried out.
    /// A proxy answers 502 or 504 for a request it has passed on.
    @Test("A refusal that leaves the outcome open is reported as unknown", arguments: [
        (HTTPRequestEffect.writesTheSame, true, 409, true),
        (.writesTheSame, true, 503, true),
        (.writesTheSame, true, 400, false),
        (.writesTheSame, false, 409, false),
        (.writesOnce, true, 400, true),
        (.writesOnce, false, 400, false),
        (.writes, false, 504, true),
        (.writes, false, 503, false),
        (.reads, true, 504, false),
        (.undoneWhenLost, false, 502, false),
    ])
    func refusal(effect: HTTPRequestEffect, losesTheFirst: Bool, status: Int, isUnknown: Bool) async throws {
        let request = self.request(timeLimit: 60)
        var reported: DriverError?
        do {
            let (_, response) = try await effect.send(request) { request, onNewConnection in
                if losesTheFirst, !onNewConnection { throw URLError(.networkConnectionLost) }
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            #expect((response as? HTTPURLResponse)?.statusCode == status)
        } catch let error as DriverError {
            reported = error
        }
        #expect((reported?.isWriteOutcomeUnknown ?? false) == isUnknown)
    }
}
