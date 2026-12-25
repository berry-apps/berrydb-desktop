import AppKit
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// Every state of the schema history, for a person to look at.
@MainActor
@Suite("Schema history pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SchemaHistoryPictures {
    typealias Entry = GraphReader.ChangeEntry
    typealias Column = SchemaDefinition.Column

    private struct Unreadable: Error, LocalizedError {
        var errorDescription: String? { "database is locked" }
    }

    private static let wide = CGSize(width: 1_000, height: 640)
    private static let narrow = CGSize(width: 620, height: 420)
    private static let day = Date(timeIntervalSince1970: 1_797_000_000)

    private func mark(_ id: Int64, added: Int = 0, changed: Int = 0, removed: Int = 0, keys: Int = 0) -> SchemaChangeRecord {
        SchemaChangeRecord(
            id: id, profileID: UUID(), at: Self.day.addingTimeInterval(Double(id) * 86_400 * 3),
            added: added, changed: changed, removed: removed, relationsAdded: keys, relationsRemoved: 0
        )
    }

    private func entry(
        _ kind: Entry.Kind, _ name: String, database: String? = "shop", objectKind: String = "table",
        diff: SchemaDefinitionDiff? = nil, relation: String? = nil
    ) -> Entry {
        Entry(at: Self.day, kind: kind, database: database, name: name, objectKind: objectKind, diff: diff, relation: relation)
    }

    /// One of everything the history can say.
    private var everyKind: [Entry] {
        let before = SchemaDefinition(columns: [
            Column(name: "id", type: "bigint", nullable: false, defaultValue: nil, primaryKey: true),
            Column(name: "code", type: "varchar(64)", nullable: true, defaultValue: nil, primaryKey: false),
            Column(name: "status", type: "text", nullable: true, defaultValue: "'new'", primaryKey: false),
            Column(name: "fax", type: "text", nullable: true, defaultValue: nil, primaryKey: false),
        ], indexes: [
            .init(name: "customer_code", unique: false, columns: ["code", "status"]),
            .init(name: "customer_fax", unique: false, columns: ["fax"]),
        ])
        let after = SchemaDefinition(columns: [
            Column(name: "id", type: "bigint", nullable: false, defaultValue: nil, primaryKey: true),
            Column(name: "status", type: "text", nullable: false, defaultValue: nil, primaryKey: false),
            Column(name: "code", type: "varchar(32)", nullable: false, defaultValue: nil, primaryKey: false),
            Column(name: "email", type: "text", nullable: true, defaultValue: nil, primaryKey: false),
        ], indexes: [
            .init(name: "customer_code", unique: true, columns: ["code"]),
            .init(name: "customer_email", unique: true, columns: ["email"]),
        ])
        return [
            entry(.changed, "customer", diff: SchemaDefinition.diff(from: before, to: after)),
            entry(.added, "customer", database: "archive"),
            entry(.added, "open_orders", objectKind: "view"),
            entry(.removed, "import_log"),
            entry(.changed, "orders"),
            entry(.relationAdded, "orders", relation: "shop.orders.customer_id -> shop.customer.id"),
            entry(.relationRemoved, "payments", relation: "shop.payments.order_id -> shop.orders.id"),
        ]
    }

    private func write(
        _ name: String, size: CGSize = wide, marks: [SchemaChangeRecord], openAt: Int64? = nil, only object: SchemaObjectKey? = nil,
        touching: [SchemaChangeRecord] = [], isRecorded: Bool = true,
        entries: @escaping @MainActor (Int64, String?) async throws -> SchemaHistoryModel.Page
    ) async throws {
        try await ViewSnapshot.write(name, size: size, settle: .milliseconds(400), TimeMachineView(
            graphChangedAt: nil, start: openAt.map { .init(changeID: $0, serial: 1) }, object: .constant(object),
            marks: { $0 == nil ? marks : touching }, entries: { id, _, cursor in try await entries(id, cursor) },
            reveal: { changed in changed.name == "import_log" ? nil : {} },
            recorded: { isRecorded ? [object].compactMap(\.self) : [] }, onClose: {}
        ))
    }

    @Test func everyState() async throws {
        let marks = [mark(3, added: 2, changed: 2, removed: 1, keys: 1), mark(2, changed: 1), mark(1, added: 14, keys: 9)]
        let all = everyKind

        try await write("history-changes", marks: marks) { _, _ in (all, nil) }
        try await write("history-changes-narrow", size: Self.narrow, marks: marks) { _, _ in (all, nil) }
        // The changes a sample came with are told by their distances.
        let sample = zip(marks, [4.0, 18, 40]).map { record, days in
            var dated = record
            dated.at = Self.day.addingTimeInterval(-days * 86_400)
            return dated
        }
        try await write("history-sample", marks: sample) { _, _ in (all, nil) }
        try await write("history-foreign-keys", marks: marks) { _, _ in (Array(all.suffix(3)), nil) }
        try await write("history-first-record", marks: marks, openAt: 1) { _, _ in (all, nil) }
        try await write("history-empty", marks: []) { _, _ in ([], nil) }
        try await write("history-change-loading", marks: marks) { _, _ in
            try await Task.sleep(for: .seconds(30))
            return ([], nil)
        }
        try await write("history-change-loading-more", marks: marks) { _, cursor in
            if cursor != nil { try await Task.sleep(for: .seconds(30)) }
            return (Array(all.prefix(2)), "next")
        }
        try await write("history-change-failed", marks: marks) { _, _ in throw Unreadable() }
        try await write("history-change-not-kept", marks: marks) { _, _ in ([], nil) }

        // One table: what each check did to it.
        let customer = SchemaObjectKey(database: "shop", name: "customer", kind: "table")
        let touching = [mark(3, changed: 1, keys: 1), mark(2, changed: 1)]
        try await write("history-one-table", marks: marks, only: customer, touching: touching) { _, _ in (Array(all.prefix(1)), nil) }
        let long = SchemaObjectKey(database: "warehouse_reporting", name: "customer_addresses_with_history_of_every_change", kind: "table")
        try await write("history-one-table-narrow", size: Self.narrow, marks: marks, only: long, touching: touching) { _, _ in (Array(all.prefix(1)), nil) }
        for (name, size) in [("history-one-table-unchanged", Self.wide), ("history-one-table-unchanged-narrow", Self.narrow)] {
            try await write(name, size: size, marks: marks, only: long) { _, _ in ([], nil) }
            try await write(name + "-not-recorded", size: size, marks: marks, only: long, isRecorded: false) { _, _ in ([], nil) }
        }
        let choices = [("archive", "customer", "table"), ("shop", "customer", "table"), ("shop", "open_orders", "view"), ("shop", "orders", "table")]
        try await ViewSnapshot.write("history-picker", size: CGSize(width: 320, height: 200), settle: .milliseconds(300), SchemaObjectPicker(load: {
            choices.map { SchemaObjectKey(database: $0.0, name: $0.1, kind: $0.2) }
        }, onChoose: { _ in }))

        let many = (0..<3_000).map { entry(.added, String(format: "table_%04d", $0)) }
        try await write("history-large", marks: [mark(2, added: 3_000), mark(1, added: 2)]) { _, cursor in
            let start = cursor.flatMap(Int.init) ?? 0
            let end = min(start + 200, many.count)
            return (Array(many[start..<end]), end < many.count ? String(end) : nil)
        }

        try await ViewSnapshot.write("history-loading", size: Self.narrow, settle: .milliseconds(300), TimeMachineView(
            graphChangedAt: nil, marks: { _ in
                try await Task.sleep(for: .seconds(30))
                return []
            }, entries: { _, _, _ in ([], nil) }, reveal: { _ in nil }, onClose: {}
        ))
        try await ViewSnapshot.write("history-failed", size: Self.narrow, settle: .milliseconds(300), TimeMachineView(
            graphChangedAt: nil, marks: { _ in throw Unreadable() }, entries: { _, _, _ in ([], nil) }, reveal: { _ in nil }, onClose: {}
        ))
    }
}

/// The line above the object list, at the width of the sidebar.
@MainActor
@Suite("Schema check line pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SchemaCheckLinePictures {
    @Test func everyState() async throws {
        let day = Date(timeIntervalSince1970: 1_797_000_000)
        let notes: [SchemaCheckNote] = [
            .changed(count: 12, since: day, firstChangeID: 4), .changed(count: 1, since: day, firstChangeID: 4),
            .unchanged(since: day), .recorded,
            .notChecked(.failed(.timeout)), .notChecked(.failed(.connectionFailed)), .notChecked(.production),
        ]
        try await ViewSnapshot.write("check-line", size: CGSize(width: 260, height: 340), VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                SchemaCheckLine(note: note) { _ in }
                Divider()
            }
            Spacer()
        })
    }
}

/// The question before a sample is reset, as its alert draws it. In the
/// light look only: drawn outside a window on the screen, the alert has no
/// background of its own, and its light text on none cannot be read.
@MainActor
@Suite("Sample reset pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SampleResetPictures {
    @Test func theQuestion() throws {
        let folder = try #require(ViewSnapshot.folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let alert = UnsavedWorkAlert.make(for: UnsavedWork(step: .resettingSample(L("Sample Database")), items: []))
        alert.window.appearance = ViewSnapshot.Look.light.appearance
        alert.layout()
        let view = try #require(alert.window.contentView)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("reset-alert.light.png"))
    }
}
