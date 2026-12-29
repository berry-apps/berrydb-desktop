import AppKit
import BerryDriverKit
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
            schema: .checked, start: openAt.map { .init(changeID: $0, serial: 1) }, object: .constant(object),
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
            schema: .checked, marks: { _ in
                try await Task.sleep(for: .seconds(30))
                return []
            }, entries: { _, _, _ in ([], nil) }, reveal: { _ in nil }, onClose: {}
        ))
        try await ViewSnapshot.write("history-failed", size: Self.narrow, settle: .milliseconds(300), TimeMachineView(
            schema: .checked, marks: { _ in throw Unreadable() }, entries: { _, _, _ in ([], nil) }, reveal: { _ in nil }, onClose: {}
        ))
    }

    // MARK: Functions, procedures and triggers

    private static let body = (1...60).map { line in
        line == 1 ? "CREATE PROCEDURE shop.close_month AS" : line == 60 ? "END" : "  UPDATE shop.orders SET step = \(line) WHERE closed_at IS NULL;"
    }.joined(separator: "\n")

    private static let noFacts = RoutineFacts(settings: [], events: [])

    /// One of everything that can be said about a routine.
    private var routineRows: [(row: RoutineChangeRow, texts: [Int64: String])] {
        typealias Changed = ChangedRoutines
        func id(_ name: String, _ kind: RoutineID.Kind = .procedure) -> RoutineID { ListedRoutines.id(name, kind, on: kind == .trigger ? "orders" : nil) }
        func trigger(isDisabled: Bool) -> RoutineFacts {
            RoutineFacts(settings: [], timing: "AFTER", events: [.insert], isDisabled: isDisabled)
        }
        func row(
            _ number: Int64, _ id: RoutineID, _ kind: RoutineChange.Kind, from old: RoutineFacts? = Self.noFacts, to new: RoutineFacts? = Self.noFacts,
            gap: RoutineGap? = nil, texts: (String?, String?) = (nil, nil)
        ) -> (row: RoutineChangeRow, texts: [Int64: String]) {
            var kept: [Int64: String] = [:]
            kept[number] = texts.0
            kept[number + 1] = texts.1
            let before = old.map { Changed.version(number, of: id, $0) }, after = new.map { Changed.version(number + 1, of: id, $0, gap: gap) }
            return (Changed.row(kind, before, after), kept)
        }
        var owned = Self.noFacts, other = Self.noFacts
        owned.signature = "(customer_id integer)"
        owned.runsAs = .caller
        other.signature = "(customer_id bigint)"
        other.runsAs = .owner(nil)
        other.settings = ["search_path=shop"]
        let changed = Self.body.replacingOccurrences(of: "step = 30 WHERE", with: "step = 31, note = 'late' WHERE")
        return [
            row(10, id("close_month"), .changed, texts: (Self.body, changed)),
            row(20, id("customer_total", .function), .changed, from: owned, to: other, texts: ("x", "x")),
            row(30, id("log_insert", .trigger), .changed, from: trigger(isDisabled: false), to: trigger(isDisabled: true), texts: ("x", "x")),
            row(40, id("daily_mail"), .added, from: nil),
            row(50, id("old_import"), .removed, to: nil, texts: (Self.body, nil)),
            row(60, id("sealed"), .changed, gap: .encrypted, texts: ("x", nil)),
            row(70, id("tabs"), .changed, texts: ("BEGIN\n  x;\nEND", "BEGIN\n    x;\nEND")),
            row(80, id("sync_users"), .changed, from: nil),
        ]
    }

    private func writeRoutines(
        _ name: String, size: CGSize = CGSize(width: 1_000, height: 1_400), marks: [SchemaChangeRecord],
        rows: [(row: RoutineChangeRow, texts: [Int64: String])], only routine: RoutineID? = nil, openAt: Int64? = nil,
        entries: [Entry] = [], prepare: (NSView) async throws -> Void = { _ in }
    ) async throws {
        let list = rows.map(\.row), texts = rows.reduce(into: [Int64: String]()) { $0.merge($1.texts) { first, _ in first } }
        let history = RoutineHistory(
            marks: { _ in marks.filter { $0.routineCount > 0 } }, rows: { _, _ in list }, text: { try RoutineTextChange($0, texts: texts) },
            recorded: { list.map(\.routine) }
        )
        let schema = StoredSchemaPanel.showing(checked: Self.day, objects: 12, routinesFrom: marks.last?.at.addingTimeInterval(60))
        try await ViewSnapshot.write(name, size: size, settle: .milliseconds(600), prepare: prepare, TimeMachineView(
            schema: schema, start: openAt.map { .init(changeID: $0, serial: 1) }, marks: { _ in marks },
            entries: { _, _, _ in (entries, nil) }, reveal: { _ in {} }, routine: .constant(routine), routines: history,
            openRoutine: { id in id.name == "sealed" ? nil : {} }, onClose: {}
        ))
    }

    @Test func routines() async throws {
        let rows = routineRows
        var marks = [
            ChangedRoutines.mark(4, changed: 5), ChangedRoutines.mark(3, tables: 1, changed: 5),
            ChangedRoutines.mark(2, added: 1, removed: 2, gaps: #"[{"missingRight":{}}]"#), ChangedRoutines.mark(1, tables: 9, changed: 1),
        ]
        marks[1].isAfterMove = true
        let table = [entry(.added, "bills")]
        try await writeRoutines("history-routines", marks: marks, rows: rows)
        try await writeRoutines("history-routines-narrow", size: CGSize(width: 620, height: 1_000), marks: marks, rows: rows)
        try await writeRoutines("history-routines-beside-tables", marks: marks, rows: rows, openAt: 3, entries: table)
        try await writeRoutines("history-routines-first-record", size: Self.wide, marks: marks, rows: Array(rows.prefix(1)), openAt: 1)
        let one = ChangedRoutines.procedure
        try await writeRoutines("history-one-routine", size: Self.wide, marks: marks, rows: Array(rows.prefix(1)), only: one)
        try await writeRoutines("history-one-routine-unchanged", size: Self.narrow, marks: [ChangedRoutines.mark(1, tables: 9)], rows: [], only: one)

        let unseen = [RoutineChange.Kind.noLongerListed, .nowListed].enumerated().map { number, kind in
            let version = ChangedRoutines.version(Int64(number + 1), of: ListedRoutines.id("total_\(number)", .function))
            return (row: ChangedRoutines.row(kind, kind == .nowListed ? nil : version, kind == .nowListed ? version : nil), texts: [Int64: String]())
        }
        try await writeRoutines("history-routines-not-listed", size: Self.wide, marks: marks, rows: unseen, openAt: 2)

        let choices = rows.map(\.row.routine)
        try await ViewSnapshot.write("history-picker-routines", size: CGSize(width: 320, height: 300), settle: .milliseconds(300), SchemaObjectPicker(load: {
            [SchemaObjectKey(database: "shop", name: "orders", kind: "table")]
        }, routines: { choices }, onChoose: { _ in }))
    }

    /// At its start and scrolled to its end.
    @Test func thousandsOfRoutines() async throws {
        let changed = Self.body.replacingOccurrences(of: "step = 30 WHERE", with: "step = 31 WHERE")
        let rows = (0..<5_000).map { number in
            let first = Int64(number * 2 + 1), id = ListedRoutines.id("routine_\(number)")
            return (
                row: ChangedRoutines.row(.changed, ChangedRoutines.version(first, of: id), ChangedRoutines.version(first + 1, of: id)),
                texts: [first: Self.body, first + 1: changed]
            )
        }
        let marks = [ChangedRoutines.mark(2, changed: 5_000), ChangedRoutines.mark(1, tables: 9)]
        try await writeRoutines("history-routines-large", size: Self.wide, marks: marks, rows: rows)
        try await writeRoutines("history-routines-large-end", size: Self.wide, marks: marks, rows: rows) { view in
            let scroll = try #require(Self.scrollViews(in: view).max { $0.frame.width < $1.frame.width })
            let end = (scroll.documentView?.bounds.height ?? 0) - scroll.contentSize.height
            scroll.contentView.scroll(to: CGPoint(x: 0, y: max(end, 0)))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(600))
        }
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        ([view as? NSScrollView].compactMap(\.self)) + view.subviews.flatMap { scrollViews(in: $0) }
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
        try await ViewSnapshot.write("check-line", size: CGSize(width: 260, height: 460), VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                SchemaCheckLine(note: note) { _ in }
                Divider()
            }
            ForEach(Array(notes.prefix(4).enumerated()), id: \.offset) { _, note in
                SchemaCheckLine(note: note, isWithoutRoutines: true) { _ in }
                Divider()
            }
            Spacer()
        })
    }
}

/// The question before a sample is reset, as its alert draws it.
@MainActor
@Suite("Sample reset pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct SampleResetPictures {
    @Test func theQuestion() throws {
        try ViewSnapshot.write("reset-alert", UnsavedWorkAlert.make(for: UnsavedWork(step: .resettingSample(L("Sample Database")), items: [])))
    }
}
