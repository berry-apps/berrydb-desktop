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
    /// An earlier state of the schema: how many days before the sample file
    /// was made it was recorded, and the statements that turn the state
    /// recorded after it back into this one.
    struct EarlierVersion: Sendable {
        let daysBefore: Double
        let undo: String
    }

    /// How many days before the sample file was made its present schema was
    /// recorded.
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

    /// The instant the sample's recorded history ends before: when its file
    /// was made. Every pass over the file itself comes later, so a change
    /// recorded before this instant is sample data. Nil when the file is not
    /// there.
    static func historyEnd(of url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
    }

    /// `historyEnd` of the file at `path` when it is the first sample by its
    /// name and folder, wherever the data folder is. It only labels entries
    /// of the schema history; nothing is written or deleted by it.
    static func storeHistoryEnd(ofFileAt path: String) -> Date? {
        let url = URL(fileURLWithPath: path)
        guard url.lastPathComponent == Edition.store.fileName,
              url.deletingLastPathComponent().lastPathComponent == folderName
        else { return nil }
        return historyEnd(of: url)
    }

    /// Writes the history into `store` for `profileID`, which must have no
    /// stored schema yet. The states are built from `script` in a folder
    /// beside the sample, inside the app's own data folder, and removed
    /// again.
    static func recordHistory(
        profileID: UUID, store: BerryStore, script: String, before end: Date, beside url: URL, passGate: HarvestPassGate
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
            source.withLock { $0 = nil }
            await connection.close()
            guard case .updated = outcome else {
                throw BuildError(message: L("The sample history could not be recorded."))
            }
        }
    }
}
