import BerryDriverKit
import BerryDriverTestKit
import Foundation
import SwiftUI
import Synchronization
import Testing

@testable import BerryCore
@testable import BerryUI

/// Run and Measure in an editor tab: what is said before, and what the tab
/// shows afterwards.
@MainActor
@Suite("Measuring in an editor tab", .serialized, .oneKeyboard)
struct EditorMeasurementTests {
    private struct Answers: WritePrompter {
        let isApproved: Bool
        func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
            isApproved ? .approved(typed: prompt.expectedTypedName) : .declined
        }
    }

    private static let write = "DELETE FROM orders WHERE id = 1"
    private static let document = """
        [{"Plan": {"Node Type": "Seq Scan", "Relation Name": "orders", "Alias": "orders", "Startup Cost": 0, "Total Cost": 1,
        "Plan Rows": 1, "Plan Width": 4, "Actual Startup Time": 0.1, "Actual Total Time": 20, "Actual Rows": 1, "Actual Loops": 1},
        "Planning Time": 0.1, "Triggers": [], "Execution Time": 21}]
        """
    /// A read of a large table, about which the reading of the plan asks more.
    private static let filtered = document.replacingOccurrences(
        of: "\"Actual Loops\": 1}", with: "\"Actual Loops\": 1, \"Filter\": \"(id = 1)\", \"Rows Removed by Filter\": 99999}"
    )
    private static let plan = RecordedConnection.Reply.rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json(document)]])

    private func document(_ text: String) -> EditorDocument {
        let document = EditorDocument(title: "Measure", text: text)
        document.measurementDriver = SplitPlans.driverType
        return document
    }

    private func finish(_ document: EditorDocument) async throws -> EditorResult {
        try await until { await !document.isRunning }
        try await until { await document.results.last?.plan?.reading != nil }
        return try #require(document.results.last)
    }

    private func notice(_ result: EditorResult) -> MeasurementNotice? {
        if case .notMeasured(let notice) = result.plan?.reading { notice } else { nil }
    }

    @Test func aReadIsMeasuredAtOnce() async throws {
        let main = RecordedConnection(matching: .contains), side = RecordedConnection(matching: .contains, replies: [Self.plan])
        let plans = SplitPlans(main: main, side: side), document = self.document("SELECT * FROM orders")
        document.measure(on: plans.session)
        guard case .plan(_, let outline) = try await finish(document).plan?.reading else {
            Issue.record("not read")
            return
        }
        #expect(document.measurementToReview == nil)
        #expect(outline.isMeasured && outline.basis == .time)
        #expect(main.statements.isEmpty && side.statements.last == "ROLLBACK")
    }

    @Test func aStatementIsMeasuredWithItsValues() async throws {
        let main = RecordedConnection(matching: .contains), side = RecordedConnection(matching: .contains, replies: [Self.plan])
        let plans = SplitPlans(main: main, side: side), document = self.document("SELECT * FROM orders WHERE id = :id")
        document.measure(on: plans.session)
        #expect(!document.isRunning && document.results.isEmpty)
        #expect(document.parameters.problems == [":id": .missing])
        #expect(main.statements.isEmpty && side.statements.isEmpty)

        document.parameters.inputs[":id"] = ParameterInput(type: .integer, text: "1")
        document.measure(on: plans.session)
        let result = try await finish(document)
        guard case .plan? = result.plan?.reading else {
            Issue.record("not read")
            return
        }
        let sent = side.calls.filter { $0.parameterCount > 0 }
        #expect(sent.count == 1 && sent.first?.sql?.hasSuffix("WHERE id = $1::integer") == true)
        #expect(result.plan?.holdsParameterValues == true && result.parameters.map(\.name) == [":id"])
    }

    @Test func aWriteIsShownBeforeItRuns() async throws {
        let side = RecordedConnection(matching: .contains, replies: [Self.plan])
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        let review = try #require(document.measurementToReview)
        #expect(review.measurement.statement == Self.write && side.statements.isEmpty && !document.isRunning)

        document.measure(review, within: .seconds(600), on: plans.session, presenter: Answers(isApproved: false))
        try await until { await !document.isRunning }
        #expect(side.statements.isEmpty && document.results.isEmpty)

        document.measure(review, within: .seconds(600), on: plans.session, presenter: Answers(isApproved: true))
        guard case .plan = try await finish(document).plan?.reading else {
            Issue.record("not read")
            return
        }
        #expect(side.statements.last == "ROLLBACK")
    }

    /// The tab waits until it knows that the change was rolled back.
    @Test func stopSaysThatTheChangeWasRolledBack() async throws {
        let held = HeldStatement("EXPLAIN")
        let side = RecordedConnection(matching: .contains, replies: [Self.plan], hold: held.hold)
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        document.measure(
            try #require(document.measurementToReview), within: .seconds(3_600), on: plans.session,
            presenter: Answers(isApproved: true)
        )
        try await until { side.statements.contains { $0.contains("EXPLAIN") } }
        #expect(document.results.last?.plan?.work == .measuring)
        document.stop()
        #expect(document.results.last?.plan?.work == .undoing(isWrite: true) && document.isRunning)
        let notice = try #require(try await self.notice(finish(document)))
        #expect(notice.title == "Stopped. The changes were rolled back." && !notice.isWarning)
        #expect(side.statements.last == "ROLLBACK")
    }

    /// The plan is there although the server still puts the rows back.
    @Test func thePlanIsShownWhenTheUserLeavesTheRollback() async throws {
        let isUndone = FirstAnswer<Void>()
        defer { isUndone.give(()) }
        let side = RecordedConnection(matching: .contains, replies: [Self.plan]) { sql in
            if sql == "ROLLBACK" { await isUndone.value() }
        }
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        document.measure(
            try #require(document.measurementToReview), within: .seconds(3_600), on: plans.session,
            presenter: Answers(isApproved: true)
        )
        try await until { await document.results.last?.plan?.work == .undoing(isWrite: true) }
        document.stop()
        let plan = try #require(try await finish(document).plan)
        guard case .plan? = plan.reading else {
            Issue.record("not read")
            return
        }
        #expect(plan.warning?.title == "The server had not finished undoing the changes.")
    }

    /// The second click of a double click comes when the plan is being read.
    @Test func aSecondClickOnStopWaitingDoesNotEndTheReading() async throws {
        let isUndone = FirstAnswer<Void>(), isKnown = FirstAnswer<Void>(), isReading = Mutex(false)
        defer {
            isUndone.give(())
            isKnown.give(())
        }
        let side = RecordedConnection(matching: .contains, replies: [
            .rows("EXPLAIN", columns: ["QUERY PLAN"], rows: [[.json(Self.filtered)]])
        ]) { sql in
            if sql == "ROLLBACK" { await isUndone.value() }
        }
        let main = RecordedConnection(matching: .contains, holdTableDetail: {
            isReading.withLock { $0 = true }
            await isKnown.value()
        })
        let plans = SplitPlans(main: main, side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        document.measure(
            try #require(document.measurementToReview), within: .seconds(3_600), on: plans.session,
            presenter: Answers(isApproved: true)
        )
        try await until { await document.results.last?.plan?.work == .undoing(isWrite: true) }
        document.stop()
        try await until { isReading.withLock { $0 } }
        document.stop()
        isKnown.give(())
        let plan = try #require(try await finish(document).plan)
        guard case .plan? = plan.reading else {
            Issue.record("not read")
            return
        }
        #expect(plan.warning != nil)
    }

    /// Nothing was rolled back when the statement was never sent.
    @Test func anErrorBeforeTheStatementSaysNothingOfARollback() async throws {
        let side = RecordedConnection(matching: .contains, replies: [.fails("BEGIN")])
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        document.measure(
            try #require(document.measurementToReview), within: .seconds(600), on: plans.session, presenter: Answers(isApproved: true)
        )
        try await until { await !document.isRunning }
        #expect(document.failedResult?.plan?.isRolledBack == false)
    }

    /// Whatever became of the plan. The icon is the only orange there.
    @Test func theWarningStandsAboveEveryState() async throws {
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: RecordedConnection(matching: .contains))
        let buffer = ResultBuffer()
        buffer.consume(AsyncThrowingStream { $0.finish() })
        await buffer.waitUntilFinished()
        for (name, reading) in [("steps", PlanResult.Reading.noSteps), ("stopped", .stopped), ("unreadable", .unreadable(isTooLarge: false))] {
            var plan = PlanResult(statement: Self.write, session: plans.session)
            plan.reading = reading
            #expect(try await !isOrangeAtTheTop(plan, buffer), "\(name)")
            plan.warning = MeasurementNotice(.endedEarly)
            #expect(try await isOrangeAtTheTop(plan, buffer), "\(name)")
            try await ViewSnapshot.write(
                "measure-warning-\(name)", size: NSSize(width: 560, height: 300),
                looks: ViewSnapshot.folder == nil ? [] : ViewSnapshot.Look.allCases,
                PlanResultView(plan: plan, buffer: buffer, showsOriginal: false)
            )
        }
    }

    private func isOrangeAtTheTop(_ plan: PlanResult, _ buffer: ResultBuffer) async throws -> Bool {
        let picture = try await ViewSnapshot.picture(
            of: PlanResultView(plan: plan, buffer: buffer, showsOriginal: false), size: NSSize(width: 560, height: 300)
        )
        return (0..<60).contains { y in
            (0..<80).contains { x in
                guard let color = picture.colorAt(x: x, y: y) else { return false }
                return color.redComponent > 0.8 && color.greenComponent < 0.75 && color.blueComponent < 0.4
            }
        }
    }

    @Test func anErrorOfTheStatementSaysThatNothingIsLeft() async throws {
        let side = RecordedConnection(matching: .contains, replies: [
            .fails("EXPLAIN", with: DriverError.queryFailed(message: "duplicate key", code: nil))
        ])
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        document.measure(
            try #require(document.measurementToReview), within: .seconds(600), on: plans.session, presenter: Answers(isApproved: true)
        )
        try await until { await !document.isRunning }
        #expect(document.failedResult?.failure?.message == "duplicate key" && document.failedResult?.plan?.isRolledBack == true)
    }

    /// Typed and not left, as it is when the button is clicked.
    @Test func theLimitThatIsTypedCounts() async throws {
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: RecordedConnection(matching: .contains))
        var started: [Duration] = []
        let sheet = MeasurementSheet(measurement: measurement(isWrite: true), session: plans.session) { started.append($0) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 460), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: sheet)
        window.contentView?.layoutSubtreeIfNeeded()
        let editor = try ViewSnapshot.editor(in: #require(window.contentView))
        editor.selectAll(nil)
        editor.insertText("90", replacementRange: editor.selectedRange())
        let back = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        for _ in 0..<7_500 where started.isEmpty {
            _ = window.performKeyEquivalent(with: back)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(started == [.seconds(90)])
        for typed in ["", "0", "3601", "1.5", "a"] { #expect(MeasurementSheet.limit(typed) == nil, "\(typed)") }
        #expect(MeasurementSheet.limit(" 45 ") == 45)
    }

    @Test func theLimitCanBeChangedAfterwards() async throws {
        let held = HeldStatement("EXPLAIN")
        let side = RecordedConnection(matching: .contains, replies: [Self.plan], hold: held.hold)
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        let review = try #require(document.measurementToReview)
        document.measurementToReview = nil
        document.measure(review, within: .milliseconds(1), on: plans.session, presenter: Answers(isApproved: true))
        let notice = try #require(try await self.notice(finish(document)))
        #expect(notice.isAtLimit && notice.detail == "The changes were rolled back.")
        document.reviewMeasurementAgain()
        #expect(document.measurementToReview?.id == review.id)
    }

    @Test func theReasonIsShownWhenAStatementCannotBeMeasured() async throws {
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: RecordedConnection(matching: .contains))
        let document = self.document("CREATE TABLE t (id int)")
        document.measure(on: plans.session)
        let notice = try #require(try await self.notice(finish(document)))
        #expect(notice.title == "This statement cannot be measured.")
        #expect(notice.detail == "Only SELECT, INSERT, UPDATE, DELETE and MERGE can be measured.")
        #expect(document.failedResult == nil)
    }

    /// Before the server has the statement there is nothing to undo.
    @Test func stopBeforeTheStatementIsSentUndoesNothing() async throws {
        let isBegun = FirstAnswer<Void>()
        defer { isBegun.give(()) }
        let side = RecordedConnection(matching: .contains, replies: [Self.plan]) { sql in
            if sql == "BEGIN" { await isBegun.value() }
        }
        let plans = SplitPlans(main: RecordedConnection(matching: .contains), side: side), document = self.document(Self.write)
        document.measure(on: plans.session)
        try await until { await document.measurementToReview != nil }
        document.measure(
            try #require(document.measurementToReview), within: .seconds(3_600), on: plans.session,
            presenter: Answers(isApproved: true)
        )
        try await until { side.statements == ["BEGIN"] }
        document.stop()
        #expect(document.results.last?.plan?.work == .measuring)
        let notice = try #require(try await self.notice(finish(document)))
        #expect(notice.title == "Stopped before the statement was measured." && notice.detail == "The statement did not run.")
    }

    // MARK: Words

    private func measurement(isWrite: Bool, unseen: StatementMeasurement.Unseen = []) -> StatementMeasurement {
        StatementMeasurement(
            statement: Self.write, isWrite: isWrite, unseen: unseen, text: Self.write, format: .postgresJSON, setup: []
        )
    }

    /// Every sentence in both languages, with nothing left in English.
    @Test func theSentencesInBothLanguages() throws {
        let errors: [any Error] = [
            MeasurementRefused.onlyEstimates, MeasurementRefused.notOneStatement, MeasurementRefused.otherStatement,
            MeasurementRefused.asksForPlan, MeasurementRefused.actsOutside, MeasurementRefused.insertOnMySQL,
            MeasurementRefused.parametersOnMariaDB,
            MeasurementRefused.oneTableOnMySQL, MeasurementRefused.needsNewerServer(version: "8.0.40"),
            MeasurementRefused.tableWithoutTransactions("t"), MeasurementRefused.view("v"), MeasurementRefused.unclear,
            MeasurementRefused.runsProcedure, MeasurementRefused.otherServer, MeasurementRefused.foreignTable("t"), MeasurementEnded.stopped,
            MeasurementEnded.timeLimit(.seconds(90)), MeasurementEnded.noConnection, MeasurementEnded.lost,
            MeasurementEnded.notUndone(.refused("no"), cause: "x"), MeasurementEnded.notUndone(.connectionLost, cause: nil),
            MeasurementEnded.notUndone(.committed, cause: "x"), MeasurementEnded.neverSent,
            MeasurementEnded.notUndone(.endedEarly, cause: "x"), MeasurementEnded.notUndone(.partly("no"), cause: nil), MeasurementEnded.notUndone(.notWaitedFor, cause: nil),
        ]
        let english = try PlanPicture.bundle("en"), vietnamese = try PlanPicture.bundle("vi")
        for error in errors {
            for isWrite in [true, false] {
                let measurement = self.measurement(isWrite: isWrite)
                let first = try #require(MeasurementNotice(error, of: measurement, engine: "SQLite", bundle: english))
                let second = try #require(MeasurementNotice(error, of: measurement, engine: "SQLite", bundle: vietnamese))
                #expect(first.title != second.title, "\(error)")
                #expect(first.detail == nil || first.detail != second.detail, "\(error)")
            }
        }
        #expect(MeasurementNotice(DriverError.cancelled, of: nil, engine: "SQLite") == nil)

        let write = measurement(isWrite: true, unseen: [.openTransaction, .sessionState])
        let notes = MeasurementSheet.notes(on: write, bundle: english)
        #expect(notes.count == 5)
        #expect(notes[1].contains("sequence") && notes[1].contains("trigger") && notes[1].contains("without transactions"))
        #expect(notes[2].contains("locked"))
        #expect(zip(notes, MeasurementSheet.notes(on: write, bundle: vietnamese)).allSatisfy { $0 != $1 })
        #expect(MeasurementSheet.notes(on: measurement(isWrite: false)).count == 1)
        let mySQL = StatementMeasurement(
            statement: Self.write, isWrite: true, unseen: [], text: "EXPLAIN ANALYZE FORMAT=JSON " + Self.write, format: .mysqlJSON, setup: []
        )
        let more = [english, vietnamese].compactMap { MeasurementSheet.notes(on: mySQL, bundle: $0).last }
        #expect(more.count == 2 && more[0].contains("how the rows are found") && more[0] != more[1])
    }

    // MARK: Pictures

    @Test(.enabled(if: ViewSnapshot.folder != nil))
    func pictures() async throws {
        let plans = SplitPlans(
            main: RecordedConnection(matching: .contains), side: RecordedConnection(matching: .contains), isProduction: true
        )
        let write = measurement(isWrite: true, unseen: [.openTransaction, .sessionState])
        try await ViewSnapshot.write(
            "measure-sheet", size: NSSize(width: 560, height: 460), MeasurementSheet(measurement: write, session: plans.session) { _ in }
        )
        try await ViewSnapshot.write(
            "measure-sheet-read", size: NSSize(width: 560, height: 320),
            MeasurementSheet(measurement: measurement(isWrite: false, unseen: .openTransaction), session: plans.session) { _ in }
        )
        for (name, error) in [
            ("refused", MeasurementRefused.oneTableOnMySQL as any Error), ("limit", MeasurementEnded.timeLimit(.seconds(60))),
            ("lost", MeasurementEnded.lost), ("unclear", MeasurementRefused.unclear),
            ("trigger", MeasurementEnded.notUndone(.committed, cause: "The transaction ended in the trigger.")),
        ] {
            let notice = try #require(MeasurementNotice(error, of: write, engine: "MySQL"))
            try await ViewSnapshot.write(
                "measure-\(name)", size: NSSize(width: 560, height: 260), MeasurementNoticeView(notice: notice) {}
            )
        }
        for width in [900.0, 420] {
            try await ViewSnapshot.write(
                "measure-undoing-\(Int(width))", size: NSSize(width: width, height: 220),
                PlanWaitingView(since: Date(timeIntervalSinceNow: -95), work: .undoing(isWrite: true)) {}
            )
            let warning = MeasurementNotice(.connectionLost)
            try await ViewSnapshot.write(
                "measure-warning-\(Int(width))", size: NSSize(width: width, height: 80), MeasurementWarning(notice: warning)
            )
        }
        for (name, server, engine) in [
            ("join-lookups", "mysql84", "MySQL"), ("sort", "mariadb118", "MariaDB"), ("sort-spill", "mssql2022", "SQL Server"),
            ("parallel", "mssql2022", "SQL Server"),
        ] {
            let driver: DriverID = engine == "SQL Server" ? .sqlserver : .mysql
            let document = try PlanPicture.document(name + ":", in: "measured/" + server)
            try await PlanPicture.write(
                "measured-\(server)-\(name)", document, of: "SELECT 1", format: try #require(PlanReader.format(of: driver)),
                driver: driver, engine: engine
            )
        }
    }
}
