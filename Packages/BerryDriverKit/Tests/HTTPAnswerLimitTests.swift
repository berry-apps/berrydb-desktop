import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryDriverKit

@Suite("Length of an answer over HTTP")
struct HTTPAnswerLimitTests {
    private static let limit = 100_000

    /// What `session.data(for:effect:)` returns or throws for `answer`.
    private func read(
        _ answer: String, headers: [String: String] = [:], effect: HTTPRequestEffect = .reads
    ) async throws -> Result<Data, any Error> {
        let server = try LoopbackHTTPStub { _ in .answer(answer, headers: headers) }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let session = HTTPDriverSession(session: urlSession, answerLimit: Self.limit)
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/")))
        do {
            return .success(try await within { try await session.data(for: request, effect: effect).0 })
        } catch {
            return .failure(error)
        }
    }

    @Test("An answer as long as the limit is read whole")
    func longestAnswer() async throws {
        let answer = String(repeating: "a", count: Self.limit)
        let isWhole = try await read(answer).get() == Data(answer.utf8)
        #expect(isWhole)
    }

    @Test("A longer answer is an error that says so")
    func tooLong() async throws {
        let result = try await read(String(repeating: "a", count: Self.limit + 1))
        let error = #expect(throws: DriverError.self) { try result.get() }
        #expect(error?.errorDescription == DriverError.answerTooLong.errorDescription)
    }

    /// The write may have been carried out.
    @Test("A longer answer to a write leaves its outcome unknown")
    func tooLongAfterWrite() async throws {
        let result = try await read(String(repeating: "a", count: Self.limit + 1), effect: .writes)
        let error = #expect(throws: DriverError.self) { try result.get() }
        #expect(error?.isWriteOutcomeUnknown == true)
    }

    /// The largest page the drivers ask for, in numbers.
    @Test("The limit is above the longest page of vectors")
    func leavesRoomForVectors() {
        #expect(HTTPDriverSession.longestAnswer > 1000 * 4096 * 20)
    }

    @Test("A cancelled request ends as cancelled")
    func cancelled() async throws {
        let server = try LoopbackHTTPStub { _ in .hold }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let session = HTTPDriverSession(session: urlSession)
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/held")))
        let reading = Task { try await session.data(for: request, effect: .reads).0 }
        try await server.waitForRequests(1, to: "/held")

        reading.cancel()

        let error = await #expect(throws: DriverError.self) { try await within { try await reading.value } }
        #expect(error?.errorDescription == DriverError.cancelled.errorDescription)
    }

    @Test("A request of a task that is cancelled already ends as cancelled")
    func cancelledBeforeItStarts() async throws {
        let server = try LoopbackHTTPStub { _ in .hold }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let session = HTTPDriverSession(session: urlSession)
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/")))
        for _ in 0..<100 {
            let error = await #expect(throws: DriverError.self) {
                try await within {
                    withUnsafeCurrentTask { $0?.cancel() }
                    _ = try await session.data(for: request, effect: .reads)
                }
            }
            #expect(error?.errorDescription == DriverError.cancelled.errorDescription)
        }
    }

    /// The delegate queue can report the end before the caller waits, so the
    /// end is given here first. The task itself ends a second time.
    @Test("An end that comes before the caller waits is not lost")
    func endsBeforeTheWait() async throws {
        let server = try LoopbackHTTPStub { _ in .answer("later") }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/")))
        let reader = HTTPAnswerReader(limit: Self.limit)
        reader.urlSession(urlSession, task: urlSession.dataTask(with: request), didCompleteWithError: URLError(.cancelled))

        let error = await #expect(throws: URLError.self) {
            try await within { _ = try await reader.answer(to: request, in: urlSession) }
        }
        #expect(error?.code == .cancelled)
        try await server.waitForRequests(1, to: "/")
    }

    @Test("A cancel after the end leaves the answer")
    func cancelledAfterTheEnd() async throws {
        let server = try LoopbackHTTPStub { _ in .answer("whole") }
        defer { server.stop() }
        let urlSession = URLSession(configuration: .ephemeral)
        defer { urlSession.invalidateAndCancel() }
        let session = HTTPDriverSession(session: urlSession)
        let request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(server.port)/")))
        let answer = try await within {
            let data = try await session.data(for: request, effect: .reads).0
            withUnsafeCurrentTask { $0?.cancel() }
            return data
        }
        #expect(answer == Data("whole".utf8))
    }
}
