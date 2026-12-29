import BerryDriverKit
import Foundation

/// How far a reading in parts has come, with what was counted up to there. A
/// key can be a mail address or a number of a person, so it is only held in
/// memory and does not print.
public struct ReadingMark: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    enum Place: Sendable, Equatable {
        /// The key of the last row that was read.
        case key([SQLParameter])
        /// The first page that was not, of `PagesOfTable.parts[part]`.
        case page(part: Int, page: Int64)
    }

    let place: Place
    /// Nil for a mark that only bounds a statement. A reading goes on from one
    /// that has it.
    let progress: ReadingProgress?

    init(place: Place, progress: ReadingProgress? = nil) {
        self.place = place
        self.progress = progress
    }

    public var description: String { "ReadingMark" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// What a reading in parts needs to go on later.
struct ReadingProgress: Sendable, Equatable {
    let reading: TableReading
    let table: TableIdentity
    let began: Date
    let ended: Date
    let tally: ReadingTally
    /// In rows, as `largestPart` is.
    let nextPart: Int
    let largestPart: Int
}

/// What has to stay the same for the parts of a table to belong together.
struct TableIdentity: Sendable, Equatable {
    /// Without their defaults, which say nothing about the rows that are there.
    let columns: [ColumnInfo]
    /// With the numbers of pages from when the reading began.
    let key: ReadingKey
    let places: RowPlaces

    init(columns: [ColumnInfo], key: ReadingKey, places: RowPlaces) {
        self.columns = columns.map {
            ColumnInfo(
                name: $0.name, declaredType: $0.declaredType, isNullable: $0.isNullable, defaultValue: nil,
                isPrimaryKey: $0.isPrimaryKey, exactType: $0.exactType
            )
        }
        self.key = key
        self.places = places
    }

    func isStill(_ table: ReadableTable) -> Bool {
        let isSameKey = switch (key, table.key) {
        // A table that grew has more pages, and those are not read.
        case (.pages, .pages?): true
        default: table.key == key
        }
        return isSameKey && self == TableIdentity(columns: table.columns, key: key, places: table.places)
    }
}
