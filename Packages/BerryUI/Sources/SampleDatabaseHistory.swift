import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import os

/// The recorded schema history the first sample comes with, so the schema
/// history has something to show before a person's own database has changed.
///
/// Nothing is written into the store by hand. Each earlier state of the schema
/// is built as a real SQLite file, and a harvest pass reads it with a clock set
/// to the day that state stands for, oldest first. The store then holds what
/// passes over a live database would have written, with the fingerprints the
/// SQLite introspector computes, and the first real pass over the sample finds
/// nothing changed.
extension SampleDatabase {
    /// An earlier state of the schema: how many days before the moment the
    /// history is written it is dated, and the statements that turn the
    /// state recorded after it back into this one. The days count from that
    /// moment and not from the day the file was made, so every part of the
    /// history is as far from the 90 days the store keeps as it can be.
    struct EarlierVersion: Sendable {
        let daysBefore: Double
        let undo: String
    }

    /// How many days before that moment the present schema is dated.
    static let recordedDaysBefore = 4.0

    /// Newest first. Each `undo` runs on a copy of the state before it in this
    /// list, the first on a copy of the sample itself, with foreign keys not
    /// enforced: the copies are read for their schema only, so a table is
    /// simply dropped and created again where SQLite cannot alter it
    /// (https://www.sqlite.org/lang_altertable.html).
    ///
    /// Read forwards, the newest change added parcels, dropped the newsletter
    /// list, changed prices from whole cents to dollars, and reworked the
    /// indexes of `orders`. The one before it added reviews, the revenue view
    /// and the customers' city.
    static let earlierVersions = [
        EarlierVersion(daysBefore: 18, undo: """
            DROP TABLE shipment_items;
            DROP TABLE shipments;
            CREATE TABLE newsletter_signups (
                id         INTEGER PRIMARY KEY,
                email      TEXT NOT NULL UNIQUE,
                signed_up  TEXT NOT NULL
            );
            DROP TABLE products;
            CREATE TABLE products (
                id           INTEGER PRIMARY KEY,
                name         TEXT NOT NULL UNIQUE,
                category_id  INTEGER NOT NULL REFERENCES categories (id),
                price        INTEGER NOT NULL CHECK (price > 0)
            );
            CREATE INDEX products_category_id ON products (category_id);
            ALTER TABLE suppliers DROP COLUMN email;
            ALTER TABLE orders ADD COLUMN note TEXT;
            DROP INDEX orders_status_ordered_at;
            CREATE INDEX orders_ordered_at ON orders (ordered_at);
            DROP INDEX orders_customer_id;
            CREATE INDEX orders_customer_id ON orders (customer_id, ordered_at);
            """),
        EarlierVersion(daysBefore: 40, undo: """
            DROP VIEW product_revenue;
            DROP TABLE reviews;
            ALTER TABLE customers DROP COLUMN city;
            """),
    ]

    /// The instant before which the changes among `marks`, newest first, are
    /// the ones the sample came with: the moment its history was written.
    /// Nil when the oldest three are not that history. They are told by
    /// their distances, which are whole days to the fraction of a second;
    /// the checks of a connection in use never are. Nothing but the label of
    /// those entries rests on it.
    static func seededHistoryEnd(of marks: [SchemaChangeRecord]) -> Date? {
        let days = [recordedDaysBefore] + earlierVersions.map(\.daysBefore)
        let seeded = marks.suffix(days.count)
        guard seeded.count == days.count, let oldest = seeded.last, let longest = days.last else { return nil }
        let end = oldest.at.addingTimeInterval(longest * 86_400)
        let isSeeded = zip(seeded, days).allSatisfy { mark, day in abs(end.timeIntervalSince(mark.at) - day * 86_400) < 1 }
        return isSeeded ? end : nil
    }

    /// Writes the history into `store` for `profileID`, which must have no
    /// stored schema yet. The states are built from `script` in a folder
    /// beside the sample, inside the app's own data folder, and removed
    /// again.
    static func recordHistory(
        profileID: UUID, store: BerryStore, script: String, endingAt end: Date, beside url: URL, passGate: HarvestPassGate
    ) async throws {
        guard let driver = DriverRegistry.driverType(for: .sqlite) else {
            throw BuildError(message: L("The sample history could not be recorded."))
        }
        let fileManager = FileManager.default
        let folder = url.deletingLastPathComponent().appendingPathComponent(".history-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: folder) }

        var newest = folder.appendingPathComponent("0.sqlite", isDirectory: false)
        try build(at: newest, script: script)
        var states = [(file: newest, at: end.addingTimeInterval(-recordedDaysBefore * 86_400))]
        for (index, version) in earlierVersions.enumerated() {
            let file = folder.appendingPathComponent("\(index + 1).sqlite", isDirectory: false)
            try fileManager.copyItem(at: newest, to: file)
            try build(at: file, script: version.undo, enforcingForeignKeys: false)
            states.append((file, end.addingTimeInterval(-version.daysBefore * 86_400)))
            newest = file
        }

        let clock = OSAllocatedUnfairLock(initialState: end)
        let source = OSAllocatedUnfairLock<(any Introspector)?>(initialState: nil)
        let coordinator = HarvestCoordinator(
            store: store,
            introspector: { _ in
                guard let introspector = source.withLock({ $0 }) else { throw DriverError.notConnected }
                return introspector
            },
            passGate: passGate, now: { clock.withLock { $0 } }
        )
        for state in states.reversed() {
            let connection = try await driver.init().connect(.sqlite(path: state.file.path))
            source.withLock { $0 = connection.introspector }
            clock.withLock { $0 = state.at }
            let outcome = await coordinator.request(.userAction, for: profileID)
            // The outcome comes before the rules are read. Without them the
            // first pass over the sample would record a change of its own.
            await coordinator.waitUntilIdle(profileID: profileID)
            source.withLock { $0 = nil }
            await connection.close()
            guard case .updated = outcome else {
                throw BuildError(message: L("The sample history could not be recorded."))
            }
        }
    }
}
