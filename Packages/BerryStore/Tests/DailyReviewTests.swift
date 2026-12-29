import Foundation
import Testing
@testable import BerryStore

@Suite("Daily Review Store")
struct DailyReviewTests {
    private func makeStore() throws -> BerryStore {
        try BerryStore(path: ":memory:")
    }

    @Test func savesAndFetchesLatestDailyReview() throws {
        let store = try makeStore()
        let profileID = UUID()
        let now = Date()

        let record = DailyReviewRecord(
            profileID: profileID,
            generatedAt: now,
            summaryJSON: "{\"criticalCount\":1}",
            place: "a"
        )
        try store.saveDailyReview(record)

        let fetched = try store.latestDailyReview(profileID: profileID, place: "a")
        #expect(fetched != nil)
        #expect(fetched?.id == record.id)
        #expect(fetched?.profileID == profileID)
        #expect(fetched?.summaryJSON == "{\"criticalCount\":1}")
        if let fetchedDate = fetched?.generatedAt {
            #expect(abs(fetchedDate.timeIntervalSince(now)) < 0.001)
        }
    }

    @Test func returnsNilWhenNoReviewExists() throws {
        let store = try makeStore()
        let profileID = UUID()

        let fetched = try store.latestDailyReview(profileID: profileID, place: "a")
        #expect(fetched == nil)
    }

    @Test func returnsNewestReviewWhenMultipleExist() throws {
        let store = try makeStore()
        let profileID = UUID()
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let t3 = Date(timeIntervalSince1970: 1500)

        let record1 = DailyReviewRecord(profileID: profileID, generatedAt: t1, summaryJSON: "first", place: "a")
        let record2 = DailyReviewRecord(profileID: profileID, generatedAt: t2, summaryJSON: "newest", place: "a")
        let record3 = DailyReviewRecord(profileID: profileID, generatedAt: t3, summaryJSON: "middle", place: "a")

        try store.saveDailyReview(record1)
        try store.saveDailyReview(record2)
        try store.saveDailyReview(record3)

        let fetched = try store.latestDailyReview(profileID: profileID, place: "a")
        #expect(fetched?.id == record2.id)
        #expect(fetched?.summaryJSON == "newest")
    }

    @Test func isolatesReviewsByProfile() throws {
        let store = try makeStore()
        let profileA = UUID()
        let profileB = UUID()
        let now = Date()

        let recordA = DailyReviewRecord(profileID: profileA, generatedAt: now, summaryJSON: "profileA", place: "a")
        try store.saveDailyReview(recordA)

        let fetchedB = try store.latestDailyReview(profileID: profileB, place: "a")
        #expect(fetchedB == nil)

        let fetchedA = try store.latestDailyReview(profileID: profileA, place: "a")
        #expect(fetchedA?.summaryJSON == "profileA")
    }

    /// The connection was edited to lead to another server, and leads back.
    @Test func aReviewIsOfOnePlace() throws {
        let store = try makeStore(), profileID = UUID()
        for (place, time) in [("a", 1_000), ("b", 2_000), (nil, 3_000)] as [(String?, Double)] {
            try store.saveDailyReview(DailyReviewRecord(
                profileID: profileID, generatedAt: Date(timeIntervalSince1970: time), summaryJSON: place ?? "of an earlier version", place: place
            ))
        }
        for place in ["a", "b"] {
            #expect(try store.latestDailyReview(profileID: profileID, place: place)?.summaryJSON == place)
        }
        #expect(try store.latestDailyReview(profileID: profileID, place: "c") == nil)
    }
}
