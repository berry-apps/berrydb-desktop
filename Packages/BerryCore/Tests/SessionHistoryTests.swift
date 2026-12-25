import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Session history")
struct SessionHistoryTests {
    private static let start = Date(timeIntervalSince1970: 1_766_400_000)

    private static func session(
        _ pid: Int, _ state: SessionActivityState = .idle, age: Double, query: String = "SELECT 1"
    ) -> SessionSnapshot {
        SessionSnapshot(
            key: ServerSessionKey(id: ServerSessionID(Int64(pid)), start: "1"), user: "alice", database: "shop", state: state,
            rawState: "\(state)", query: query, statementAge: .seconds(age)
        )
    }

    private static func listing(_ sessions: [SessionSnapshot], at seconds: Double) -> ServerActivityListing {
        ServerActivityListing(sessions: sessions, readAt: start.addingTimeInterval(seconds), connectionID: UUID())
    }

    @Test func aMomentIsShownAsItWasRead() throws {
        var history = SessionHistory()
        let before = [Self.session(1, age: 30), Self.session(2, .active, age: 5)]
        let after = [Self.session(1, age: 35), Self.session(3, .idleInTransaction, age: 1), Self.session(4, .waiting, age: 1)]
        history.add(Self.listing(before, at: 0))
        history.add(Self.listing(after, at: 5))

        #expect(history.moments.map(\.counts.active) == [1, 0])
        #expect(history.moments.map(\.counts.waiting) == [0, 1])
        #expect(history.moments.map(\.counts.idleInTransaction) == [0, 1])
        for (moment, sessions) in zip(history.moments, [before, after]) {
            let shown = try #require(history.listing(of: moment))
            #expect(shown.sessions == sessions)
            #expect(shown.readAt == moment.readAt)
        }
    }

    /// MySQL counts ages in whole seconds, so they jump by one against the
    /// clock that the list was read by.
    @Test func aSessionThatOnlyGotOlderIsKeptOnce() {
        let many = (0..<1000).map { Self.session($0, age: 100) }
        var history = SessionHistory()
        history.add(Self.listing(many, at: 0))
        let first = history.bytes
        for step in 1...20 {
            let age = 100 + (Double(step) * 5.4).rounded(.down)
            history.add(Self.listing(many.indices.map { Self.session($0, age: age) }, at: Double(step) * 5.4))
        }
        #expect(history.bytes - first == 20 * 1000 * 8)

        // One that ran another statement in between has another age.
        let same = history.bytes
        history.add(Self.listing([Self.session(0, age: 0)], at: 113))
        #expect(history.bytes - same > 100)
    }

    /// Every list has other statements, as under a load test. The lists go,
    /// the oldest first, and the numbers of the chart stay.
    @Test func aBusyServerTakesNoMoreThanTheLimit() throws {
        let limit = 2_000_000
        var history = SessionHistory(byteLimit: limit)
        for step in 0..<60 {
            let sessions = (0..<500).map { Self.session($0, .active, age: 0, query: "SELECT \(step), \($0)") }
            history.add(Self.listing(sessions, at: Double(step) * 5))
            #expect(history.bytes <= limit)
        }
        #expect(history.moments.count == 60)
        #expect(history.moments.allSatisfy { $0.counts.active == 500 })
        let kept = history.moments.map { history.listing(of: $0) != nil }
        #expect(kept.first == false && kept.last == true)
        #expect(kept == kept.sorted { !$0 && $1 })
        let oldest = try #require(history.moments.first)
        #expect(history.listing(of: oldest) == nil)
        let newest = try #require(history.moments.last)
        #expect(history.listing(of: newest)?.sessions.count == 500)
    }

    /// A list that is larger than the limit by itself is not kept, and
    /// neither is what came before it.
    @Test func aListPastTheLimitLeavesItsNumbers() {
        var history = SessionHistory(byteLimit: 10_000)
        history.add(Self.listing([Self.session(1, age: 1)], at: 0))
        history.add(Self.listing((0..<200).map { Self.session($0, age: 1) }, at: 5))
        #expect(history.moments.count == 2)
        #expect(history.bytes == 0)
        history.add(Self.listing([Self.session(1, age: 1)], at: 10))
        #expect(history.moments.map { history.listing(of: $0) != nil } == [false, false, true])
    }

    @Test func aLongStatementIsCut() throws {
        var history = SessionHistory()
        let long = Self.session(1, .active, age: 0, query: String(repeating: "ế", count: 100_000))
        history.add(Self.listing([long], at: 0))
        let moment = try #require(history.moments.first)
        let query = try #require(history.listing(of: moment)?.sessions.first?.query)
        #expect(query.utf8.count < SessionHistory.statementLimit + 10 && query.hasSuffix("…"))
        #expect(history.bytes < 4_000)
        // The same statement is the same session, cut or not.
        let before = history.bytes
        history.add(Self.listing([long.aged(by: .seconds(5))], at: 5))
        #expect(history.bytes == before + 8)
    }

    @Test func whatIsOlderThanTheSpanGoes() {
        var history = SessionHistory()
        for step in 0...200 { history.add(Self.listing([Self.session(1, age: Double(step) * 10)], at: Double(step) * 10)) }
        #expect(history.moments.first?.readAt == Self.start.addingTimeInterval(2000 - SessionHistory.span))
        #expect(history.moments.allSatisfy { history.listing(of: $0) != nil })
        // After an hour with the tab closed over nothing is left of before.
        history.add(Self.listing([], at: 6000), followsGap: true)
        #expect(history.moments.count == 1)
        #expect(history.bytes == 0)
    }

    @Test func aClockThatIsSetBackStartsOver() {
        var history = SessionHistory()
        history.add(Self.listing([Self.session(1, age: 0)], at: 5000))
        history.add(Self.listing([Self.session(1, age: 0)], at: 0))
        #expect(history.moments.map(\.readAt) == [Self.start])
        #expect(history.moments.first?.followsGap == true)
    }
}
