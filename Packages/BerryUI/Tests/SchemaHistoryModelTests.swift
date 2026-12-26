import BerryDriverTestKit
import BerryStore
import Foundation
import Testing

@testable import BerryGraph
@testable import BerryUI

/// The schema history's loading: marks, then the selected change a page at a
/// time.
@MainActor
@Suite("Schema history model")
struct SchemaHistoryModelTests {
    private struct Unreadable: Error, LocalizedError {
        var errorDescription: String? { "the store is locked" }
    }

    /// Lets a test hold back a page until it has looked at the model.
    @MainActor
    private final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    /// A value a reading closure and its test share. The closures are bound
    /// to the main actor, like the test.
    @MainActor
    private final class Shared<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    private let profile = UUID()

    private func mark(_ id: Int64, changed: Int = 1) -> SchemaChangeRecord {
        SchemaChangeRecord(
            id: id, profileID: profile, at: Date(timeIntervalSince1970: Double(id) * 1_000),
            added: 0, changed: changed, removed: 0, relationsAdded: 0, relationsRemoved: 0
        )
    }

    private func added(_ names: String...) -> [GraphReader.ChangeEntry] {
        names.map {
            GraphReader.ChangeEntry(
                at: Date(timeIntervalSince1970: 1_000), kind: .added, database: nil, name: $0, objectKind: "table",
                diff: nil, relation: nil
            )
        }
    }

    @Test func theFirstPageIsShownWhileTheRestIsRead() async throws {
        let gate = Gate()
        let cursors = Shared<[String?]>([])
        let model = SchemaHistoryModel(marks: { _ in [mark(2), mark(1)] }, entries: { _, _, cursor in
            cursors.value.append(cursor)
            if cursor == nil { return (added("a", "b"), "page-2") }
            await gate.wait()
            return (added("c"), nil)
        })

        await model.loadMarks()
        try await within { while await model.detail?.groups.groups.count != 2 { try await Task.sleep(for: .milliseconds(2)) } }

        #expect(model.selectedID == 2)
        #expect(model.detail?.isLoading == true)
        gate.open()
        await model.detailLoad?.value
        #expect(model.detail?.groups.groups.map(\.id.name) == ["a", "b", "c"])
        #expect(model.detail?.isLoading == false)
        #expect(cursors.value == [nil, "page-2"])
    }

    /// Comparing each row with each statement takes a while in a large change,
    /// so the view gets the answers ready made.
    @Test func theOriginsOfAChangeAreWorkedOutOnce() async throws {
        let asked = Shared<[Int64?]>([])
        let known = SchemaChangeOrigins(
            after: nil, until: Date(timeIntervalSince1970: 2_000), isComplete: true, statements: [],
            place: .init(driver: .postgres, database: "shop", namesakes: nil)
        )
        let model = SchemaHistoryModel(marks: { _ in [mark(2), mark(1)] }, entries: { _, _, cursor in
            cursor == nil ? (added("a", "b"), "page-2") : (added("c"), nil)
        }, origins: { mark, _ in
            asked.value.append(mark.id)
            return .known(known)
        })

        await model.loadMarks()
        await model.detailLoad?.value
        #expect(asked.value == [2])
        let detail = try #require(model.detail)
        #expect(detail.parts.count == 3)
        for group in detail.groups.groups {
            #expect(detail.parts[group.id] == known.parts(of: group), "\(group.id.name)")
        }

        // The marks can be read again without a change of this one.
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(asked.value == [2])
    }

    /// The oldest record that only added is what the first check found. Its
    /// tables are not listed as added, and nothing of it is read.
    @Test func theFirstRecordedCheckIsNotReadAsAChange() async {
        let reads = Shared(0)
        let first = SchemaChangeRecord(
            id: 1, profileID: profile, at: Date(timeIntervalSince1970: 1_000),
            added: 14, changed: 0, removed: 0, relationsAdded: 9, relationsRemoved: 0
        )
        let model = SchemaHistoryModel(marks: { _ in [mark(2), first] }, entries: { _, _, _ in
            reads.value += 1
            return (added("a"), nil)
        })
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(reads.value == 1)

        model.selectedID = 1
        await model.detailLoad?.value

        #expect(model.detail?.markID == 1)
        #expect(model.detail?.isFirstRecord == true)
        #expect(model.detail?.isLoading == false)
        #expect(model.detail?.groups.isEmpty == true)
        #expect(reads.value == 1)

        // An oldest record that changed something is a change like any other.
        let other = SchemaHistoryModel(marks: { _ in [mark(2), mark(1)] }, entries: { _, _, _ in (added("a"), nil) })
        await other.loadMarks()
        other.selectedID = 1
        await other.detailLoad?.value
        #expect(other.detail?.isFirstRecord == false)
        #expect(other.detail?.groups.groups.count == 1)
    }

    @Test func aFailedReadOfTheMarksIsShownAndReadAgain() async {
        let fails = Shared(true)
        let model = SchemaHistoryModel(marks: { _ in
            if fails.value { throw Unreadable() }
            return [mark(1)]
        }, entries: { _, _, _ in ([], nil) })

        await model.loadMarks()
        guard case .failed("the store is locked") = model.marks else {
            Issue.record("a failed read must not show as a history without changes")
            return
        }

        fails.value = false
        await model.loadMarks()
        guard case let .loaded(marks) = model.marks else {
            Issue.record("the second read succeeded")
            return
        }
        #expect(marks.map(\.id) == [1])
    }

    /// A change that counted an object never opens as a change of nothing:
    /// a failed read is a failure, and it can be read again.
    @Test func aFailedReadOfAChangeIsAFailureNotAnEmptyChange() async {
        let fails = Shared(true)
        let model = SchemaHistoryModel(marks: { _ in [mark(1)] }, entries: { _, _, _ in
            if fails.value { throw Unreadable() }
            return (added("a"), nil)
        })

        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.detail?.failure == "the store is locked")
        #expect(model.detail?.isLoading == false)

        fails.value = false
        model.loadDetail()
        await model.detailLoad?.value
        #expect(model.detail?.failure == nil)
        #expect(model.detail?.groups.groups.map(\.id.name) == ["a"])
    }

    @Test func theHistoryOpensAtTheChangeItWasOpenedFor() async {
        let read = Shared<[Int64]>([])
        let model = SchemaHistoryModel(startID: 2, marks: { _ in [mark(3), mark(2), mark(1)] }, entries: { id, _, _ in
            read.value.append(id)
            return ([], nil)
        })

        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.selectedID == 2)

        // A later pass adds a mark; the selection stays where it is.
        await model.loadMarks()
        #expect(model.selectedID == 2)
        model.open(at: 1)
        await model.detailLoad?.value
        #expect(model.selectedID == 1)
        #expect(read.value == [2, 1])
    }

    // MARK: One table

    private let orders = SchemaObjectKey(database: "shop", name: "orders", kind: "table")

    @Test func aFilterLeavesOnlyTheChangesOfOneTable() async {
        let asked = Shared<[String]>([])
        let model = SchemaHistoryModel(marks: { object in
            object == nil ? [mark(4), mark(3), mark(2)] : [mark(3), mark(2)]
        }, entries: { id, object, _ in
            asked.value.append("\(id) \(object?.name ?? "all")")
            return (added("a"), nil)
        })
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.selectedID == 4)

        model.show(only: orders)
        await model.marksLoad?.value
        await model.detailLoad?.value
        #expect(model.shown.marks.map(\.id) == [3, 2])
        #expect(model.selectedID == 3)

        // The change a person looks at stays, whole again.
        model.show(only: nil)
        await model.marksLoad?.value
        await model.detailLoad?.value
        #expect(model.shown.marks.map(\.id) == [4, 3, 2])
        #expect(model.selectedID == 3)
        #expect(asked.value == ["4 all", "3 orders", "3 all"])
    }

    /// The first check found the table; that is no change of it. An older
    /// record of the filtered list is not taken for the first one.
    @Test func theFirstRecordIsNoChangeOfTheTable() async {
        let first = SchemaChangeRecord(
            id: 1, profileID: profile, at: Date(timeIntervalSince1970: 1_000), added: 14, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0
        )
        var addition = mark(2, changed: 0)
        addition.added = 1
        let touching = Shared<[SchemaChangeRecord]>([first])
        let model = SchemaHistoryModel(object: orders, marks: { [addition] object in
            object == nil ? [mark(3), addition, first] : touching.value
        }, entries: { _, _, _ in (added("orders"), nil) })
        await model.loadMarks()
        #expect(model.shown.marks.isEmpty && model.selectedID == nil && model.detail == nil)

        touching.value = [addition]
        await model.loadMarks()
        await model.detailLoad?.value
        #expect(model.shown.marks.map(\.id) == [2])
        #expect(model.detail?.isFirstRecord == false)
        #expect(model.detail?.groups.groups.map(\.id.name) == ["orders"])
    }

    /// "No changes" of an object that is not recorded would read as "watched
    /// and unchanged".
    @Test func anObjectThatIsNotRecordedIsToldFromOneWithoutChanges() async {
        let customers = SchemaObjectKey(database: "shop", name: "customers", kind: "table")
        let model = SchemaHistoryModel(object: customers, marks: { object in
            object == nil ? [mark(3)] : []
        }, entries: { _, _, _ in ([], nil) }, recorded: { [orders] in [orders] })
        await model.loadMarks()
        #expect(model.shown.marks.isEmpty && !model.shown.isRecorded)
        model.show(only: orders)
        await model.marksLoad?.value
        #expect(model.shown.marks.isEmpty && model.shown.isRecorded)
        model.show(only: nil)
        await model.marksLoad?.value
        #expect(model.shown.marks.count == 1 && model.shown.isRecorded)
    }

    /// What was asked for before the filter changed arrives after it.
    @Test(.timeLimit(.minutes(1))) func aLatePageOfTheWholeChangeIsDropped() async throws {
        let (marksGate, pageGate) = (Gate(), Gate())
        let customers = SchemaObjectKey(database: "shop", name: "customers", kind: "table")
        let asked = Shared(false)
        let model = SchemaHistoryModel(marks: { object in
            if object == customers {
                asked.value = true
                await marksGate.wait()
            }
            return object == customers ? [] : [mark(3), mark(2)]
        }, entries: { _, object, _ in
            if object == nil { await pageGate.wait() }
            let name = object == nil ? "everything" : "orders"
            return (added(name), nil)
        })
        await model.loadMarks()
        let whole = model.detailLoad
        model.show(only: customers)
        let late = model.marksLoad
        // Until then the task has not read which table it is for.
        while !asked.value { try await Task.sleep(for: .milliseconds(1)) }
        model.show(only: orders)
        await model.marksLoad?.value
        await model.detailLoad?.value
        pageGate.open()
        marksGate.open()
        await whole?.value
        await late?.value
        #expect(model.shown.marks.count == 2)
        #expect(model.detail?.groups.groups.map(\.id.name) == ["orders"])
    }

    @Test func aRowOfOneTableSaysWhatHappenedToIt() {
        func text(_ counts: [Int], _ kind: String = "table") -> String {
            SchemaChangeText.summary(of: SchemaChangeRecord(
                profileID: profile, at: Date(), added: counts[0], changed: counts[1], removed: counts[2],
                relationsAdded: counts[3], relationsRemoved: counts[4]
            ), only: SchemaObjectKey(database: nil, name: "orders", kind: kind))
        }
        #expect(text([0, 1, 0, 0, 0]) == "Table changed")
        #expect(text([1, 0, 0, 2, 0]) == "Table added · Foreign keys added: 2")
        #expect(text([0, 0, 1, 0, 0], "view") == "View removed")
        #expect(text([0, 0, 0, 0, 1]) == "Foreign keys removed: 1")
    }
}
