import Foundation
import GRDB

/// A generated digest of the findings, shown again on next launch,
/// NOT sent anywhere, in-app only.
public struct DailyReviewRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord, Identifiable {
    public var id: UUID
    public var profileID: UUID
    public var generatedAt: Date
    public var summaryJSON: String
    /// The `ConnectionProfile.placeFingerprint(database:)` of the connection as
    /// it was opened. Nil in one of a version that did not keep it.
    public var place: String?

    public static let databaseTableName = "daily_review"

    public init(id: UUID = UUID(), profileID: UUID, generatedAt: Date, summaryJSON: String, place: String?) {
        self.id = id
        self.profileID = profileID
        self.generatedAt = generatedAt
        self.summaryJSON = summaryJSON
        self.place = place
    }
}
