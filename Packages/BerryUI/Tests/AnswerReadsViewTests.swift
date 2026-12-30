import Foundation
import SwiftUI
import Testing

@testable import BerryAI
@testable import BerryUI

/// Where the panel shows what was read for an answer.
@MainActor
@Suite("What was read for an answer, in the panel")
struct AnswerReadsViewTests {
    private typealias Samples = AnswerReadsSamples

    private func view(_ reads: AnswerReads?, text: String = "42 orders.", isStreaming: Bool = false) -> TurnView {
        TurnView(turn: AITurn(role: .assistant, text: text, reads: reads), isStreaming: isStreaming)
    }

    private let twoReads = AnswerReadsSamples.reads([
        ("run_sql", AnswerReadsSamples.rows(100, hasMore: true)), ("run_sql", AnswerReadsSamples.rows(42)),
    ])

    // MARK: - The turn

    @Test func anAnswerOfAnEarlierVersionShowsNothing() {
        #expect(!view(nil).hasWorkingBlock && view(nil).readNotes.isEmpty)
    }

    @Test func anAnswerWithoutAStatementHasALineAndNoList() {
        let view = view(AnswerReads())
        #expect(!view.hasWorkingBlock && view.readNotes == ["No statement ran for this answer."])
    }

    @Test func aQuestionOfTheAssistantHasNoLine() {
        let view = view(AnswerReads(isNoAnswer: true), text: "Which database?")
        #expect(!view.hasWorkingBlock && view.readNotes.isEmpty)
    }

    /// It is about the list, which can be closed and far above.
    @Test func whatIsNotListedIsSaidInTheListWhereThereIsOne() {
        let others = ["Other steps ran and are not listed."]
        var none = AnswerReads()
        none.hasUnlistedCalls = true
        #expect(view(none).readNotes == others)
        var listed = twoReads
        listed.hasUnlistedCalls = true
        #expect(view(listed).readNotes.isEmpty)
        #expect(TurnWorkSummary(steps: [], duration: nil, workStartedAt: nil, reads: listed).listNotes == others)
        // The steps of a turn on screen are a list too, and still grow.
        let steps = [AIWorkStep(narration: "Asking.")]
        #expect(TurnView(turn: AITurn(role: .assistant, text: "42.", workSteps: steps, reads: none)).readNotes.isEmpty)
        #expect(TurnWorkSummary(steps: steps, duration: 3, workStartedAt: Date(), reads: none).listNotes == others)
        #expect(TurnWorkSummary(steps: steps, duration: nil, workStartedAt: Date(), reads: none).listNotes.isEmpty)
    }

    /// Before the end it is not known what else runs.
    @Test func nothingIsSaidWhileTheAnswerIsWritten() {
        #expect(view(AnswerReads(), isStreaming: true).readNotes.isEmpty)
        #expect(!view(twoReads, isStreaming: true).hasWorkingBlock)
        #expect(view(AnswerReads(), text: "").readNotes.isEmpty)
    }

    @Test func anAnswerThatWasOpenedAgainListsItsCalls() {
        #expect(view(twoReads).hasWorkingBlock && view(twoReads).readNotes.isEmpty)
        let summary = TurnWorkSummary(steps: [], duration: nil, workStartedAt: nil, reads: twoReads)
        #expect(summary.listedCalls == twoReads.calls && summary.hasBody)
        #expect(summary.isSettled && !summary.autoExpanded)
        #expect(summary.settledText == "Read: at least 142 rows from 2 statements")
    }

    /// The steps already have a row for each call.
    @Test func aTurnOnScreenAddsTheSummaryToItsTime() {
        let steps = [AIWorkStep(narration: "Counting.", actions: twoReads.calls.map { AIToolAction($0) })]
        let summary = TurnWorkSummary(steps: steps, duration: 18, workStartedAt: Date(), reads: twoReads)
        #expect(summary.listedCalls.isEmpty)
        #expect(summary.settledText == "Worked 00:18 · Read: at least 142 rows from 2 statements")
        let running = TurnWorkSummary(steps: steps, duration: nil, workStartedAt: Date(), reads: twoReads)
        #expect(running.settledText == nil && running.autoExpanded)
    }

    @Test func anAnswerCanBeCopiedWithWhatIsKnownOfIt() throws {
        let listed = try #require(view(twoReads).textWithStatements)
        #expect(listed.hasPrefix("42 orders.\n\n**Read: at least 142 rows from 2 statements**\n"))
        // Steps that are not listed, or that are listed with the question.
        var others = AnswerReads()
        others.hasUnlistedCalls = true
        #expect(view(others).textWithStatements == "42 orders.\n\nOther steps ran and are not listed.\n")
        #expect(view(Samples.afterAQuestion).textWithStatements?.contains("steps before the question") == true)
        // There were none.
        #expect(view(AnswerReads()).textWithStatements == nil)
        // Nothing is known, or not all of it yet.
        #expect(view(nil).textWithStatements == nil)
        #expect(view(twoReads, isStreaming: true).textWithStatements == nil)
        #expect(view(twoReads, text: "").textWithStatements == nil)
        // A question, without steps and with some.
        var asked = AnswerReads(isNoAnswer: true)
        #expect(view(asked).textWithStatements == nil)
        asked.add("run_sql", Samples.rows(1), text: "SELECT 1", began: Samples.day, driver: .postgres)
        #expect(view(asked).textWithStatements?.contains("SELECT 1") == true)
        // What the button is shown by, which does not make the text.
        #expect(view(asked).hasStatementsToCopy && view(others).hasStatementsToCopy)
        #expect(!view(AnswerReads()).hasStatementsToCopy && !view(twoReads, isStreaming: true).hasStatementsToCopy)
    }

    /// Both copies: the error is on screen only.
    @Test func aCopyOfAnAnswerThatBrokeOffSaysSo() throws {
        var broken = twoReads
        broken.isUnfinished = true
        let stopped = TurnView(turn: AITurn(role: .assistant, text: "42 or", isStopped: true, reads: twoReads))
        for view in [view(broken, text: "42 or"), stopped] {
            let texts = [view.copiedText, try #require(view.textWithStatements)]
            for text in texts { #expect(text.hasPrefix("42 or\n\nThe answer was stopped before it was complete.\n")) }
        }
        #expect(view(twoReads).copiedText == "42 orders." && view(nil).copiedText == "42 orders.")
    }

    /// It has a button from its first words on. A request that is sent again
    /// has the mark of the first one until it ends.
    @Test func aCopyOfAnAnswerThatIsStillWrittenSaysSo() {
        var again = twoReads
        again.isUnfinished = true
        for reads in [twoReads, again, nil] {
            #expect(view(reads, text: "42 or", isStreaming: true).copiedText == "42 or\n\nThe assistant is still answering.\n")
        }
    }

    /// The steps of a turn on screen hold the whole argument of the tool.
    @Test func theStepsOnScreenAreNotCopied() throws {
        let secret = "CREATE USER ann PASSWORD 'hunter2'"
        var reads = AnswerReads()
        let calls = reads.add("run_sql", .failed("role ann exists"), text: secret, began: Samples.day, driver: .postgres)
        let action = AIToolAction(
            name: "run_sql", status: .failed, inputs: ["tab: \(secret)"], outputs: ["error: role ann exists"], payload: secret, calls: calls
        )
        let turn = AITurn(role: .assistant, text: "It failed.", workSteps: [AIWorkStep(narration: "Adding.", actions: [action])], reads: reads)
        let text = try #require(TurnView(turn: turn).textWithStatements)
        #expect(text.contains("CREATE USER ann PASSWORD '"))
        for part in ["hunter2", "role ann exists", "Adding."] { #expect(!text.contains(part)) }
    }

    // MARK: - A row

    @Test func aToolThatRanSeveralStatementsHasARowForEach() {
        let calls = [Samples.call(rows: 1, text: "SELECT 1"), Samples.call("run_tab_statements", .failed, text: "SELECT 2")]
        let several = AIToolAction(name: "run_tab_statements", status: .completed, inputs: ["which: all"], calls: calls)
        #expect(several.statements.map(\.payload) == ["SELECT 1", "SELECT 2"])
        #expect(several.statements.map(\.status) == [.completed, .failed])
        // The tool is called without the statement.
        let one = AIToolAction(name: "run_tab_statements", status: .completed, inputs: ["which: all"], calls: [calls[0]])
        #expect(one.statements.map(\.payload) == ["SELECT 1"])
        let query = AIToolAction(name: "run_sql", status: .completed, payload: "SELECT 1", calls: [calls[0]])
        #expect(query.statements == [query])
        let running = AIToolAction(name: "run_sql", status: .running)
        #expect(running.statements == [running])
    }

    @Test func theDayIsShownWhereItChanges() {
        let night = Calendar.current.startOfDay(for: Samples.day).addingTimeInterval(-60), day = Samples.day
        func shown(_ time: Date, after previous: Date?, now: Date) -> String {
            let call = Samples.call(at: time)
            return ActionRow(action: AIToolAction(call), previousTime: previous).shownTime(of: call, now: now)
        }
        let later = day.addingTimeInterval(3 * 86_400), time = ReadTime.text(day, now: day)
        #expect(shown(day, after: nil, now: later) == ReadTime.text(day, now: later))
        #expect(shown(day, after: day, now: later) == time)
        #expect(ReadTime.text(day, now: later) != time)
        // Of today too, below a row of the day before.
        #expect(shown(day, after: night, now: day) == ReadTime.text(day, now: night))
        #expect(shown(day, after: nil, now: day) == time)
    }

    @Test func onlyAFailureLooksLikeOne() {
        let failed: (AnswerReads.Call.Outcome) -> Bool = { ActionRow(action: AIToolAction(Samples.call("run_sql", $0))).didFail }
        #expect([.done, .denied, .stopped, .failed].map(failed) == [false, false, false, true])
        // Without a record of the call, as while it runs.
        let shown: (AIToolAction.Status) -> Bool = { ActionRow(action: AIToolAction(name: "run_sql", status: $0)).didFail }
        #expect([.running, .completed, .denied, .stopped, .failed].map(shown) == [false, false, false, false, true])
        // One of the statements that a tool ran.
        let several = AIToolAction(name: "run_tab_statements", status: .completed, calls: [Samples.call("run_tab_statements", .failed)])
        #expect(ActionRow(action: several).didFail)
    }

    @Test func theTimeSaysWhatItIs() {
        let row = ActionRow(action: AIToolAction(Samples.call(rows: 1)))
        #expect(row.timeHelp == "The time is when the assistant asked. A statement that needs approval runs later.")
        // Nothing that could wait for an approval.
        let schema = Samples.call("get_schema", tables: 2)
        #expect(ActionRow(action: AIToolAction(schema)).timeHelp == nil)
        // A row without a time.
        #expect(ActionRow(action: AIToolAction(name: "run_sql", status: .running)).timeHelp == nil)
    }

    @Test func theResultCanBeOpenedWhereItIsKept() {
        let artifact = UUID()
        let kept = ActionRow(action: AIToolAction(Samples.call(rows: 42, artifact: artifact))).keptResult
        #expect(kept?.id == artifact && kept?.version == 2)
        let part = ActionRow(action: AIToolAction(Samples.call(isPart: true, artifact: artifact))).keptResult
        #expect(part?.id == artifact)
        for call in [
            Samples.call(rows: 42), Samples.call("run_sql", .failed, artifact: artifact), Samples.call(rowsAffected: 3, artifact: artifact),
        ] {
            #expect(ActionRow(action: AIToolAction(call)).keptResult == nil)
        }
    }

    @Test func aStatementThatWasCutIsOnlyShown() {
        let cut = ActionRow(action: AIToolAction(Samples.call(rows: 1, text: "SELECT id FROM orders", isTextCut: true)))
        #expect(cut.gesture(commandHeld: true) == .inspect && cut.gesture(commandHeld: false) == .inspect)
        let whole = ActionRow(action: AIToolAction(Samples.call(rows: 1, text: "SELECT 1")))
        #expect(whole.gesture(commandHeld: true) == .openInTab("SELECT 1"))
        // A turn on screen still has the whole statement.
        let onScreen = AIToolAction(
            name: "run_sql", status: .completed, payload: "SELECT id FROM orders WHERE id = 1",
            calls: [Samples.call(rows: 1, text: "SELECT id FROM orders", isTextCut: true)]
        )
        #expect(ActionRow(action: onScreen).gesture(commandHeld: true) == .openInTab("SELECT id FROM orders WHERE id = 1"))
        let long = AIToolAction(name: "run_sql", status: .completed, payload: "SELECT 1", isPayloadCut: true)
        #expect(ActionRow(action: long).gesture(commandHeld: true) == .inspect)
    }
}

/// The same in every state, for a person to look at.
@MainActor
@Suite("Answer reads pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct AnswerReadsPictures {
    private typealias Samples = AnswerReadsSamples

    /// An ordinary panel and the narrowest.
    private static let sizes = [("", CGSize(width: 420, height: 420)), ("-narrow", CGSize(width: 280, height: 520))]

    private func write(
        _ name: String, prepare: (NSView) async throws -> Void = { _ in }, _ view: some View
    ) async throws {
        for (suffix, size) in Self.sizes {
            try await ViewSnapshot.write(
                "answer-reads-\(name)\(suffix)", size: size, prepare: prepare,
                view.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            )
        }
    }

    private var reads: AnswerReads {
        let artifact = UUID()
        return Samples.reads([
            ("get_schema", .ok(#"{"objects":[{},{},{}]}"#)), ("run_sql", Samples.rows(100, hasMore: true, artifact: artifact)),
            ("run_sql", Samples.rows(42, artifact: artifact)), ("run_sql", .failed("no")), ("run_sql", .denied), ("run_sql", nil),
        ])
    }

    private func turn(_ reads: AnswerReads?) -> TurnView {
        TurnView(turn: AITurn(role: .assistant, text: "There are 42 open orders, most of them from this week.", reads: reads))
    }

    @Test func closed() async throws {
        try await write("closed", turn(reads))
    }

    @Test func open() async throws {
        try await write("open", list(reads))
        var part = AnswerReads()
        part.add("run_sql", Samples.rows(100), isCut: true, text: "SELECT id FROM orders", began: Samples.day, driver: .postgres)
        try await write("part", list(part))
        try await write("documents", list(Samples.ofDocuments([Samples.documents(10, of: 25), Samples.documents(1), .failed("no")])))
    }

    @Test func chips() async throws {
        let refs = ["Open orders", "Ad-hoc run"].map {
            ArtifactRef(artifactID: UUID(), versionNumber: 1, title: $0, kind: .editorTab)
        }
        try await write("chips", TurnView(turn: AITurn(role: .assistant, text: "Both are in tabs.", artifactRefs: refs)))
        let problem = AnswerReadsText.problem(.noLongerKept)
        try await write("not-opened", ResultOpener(problem: problem) { show in
            Button("Ad-hoc run") { show(.noLongerKept) }
        })
        // The first has its reason, at the smallest width of the panel.
        let chips = ArtifactChips(refs: refs, open: { _ in .opened }, openNewest: { _ in .opened }, problems: [0: problem ?? ""])
        try await ViewSnapshot.write(
            "answer-reads-chip-not-opened", size: CGSize(width: 300, height: 160),
            chips.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        )
    }

    private func list(_ reads: AnswerReads) -> TurnWorkSummary {
        TurnWorkSummary(steps: [], duration: nil, workStartedAt: nil, reads: reads, isExpanded: true)
    }

    /// With everything that its line can say.
    @Test func onScreen() async throws {
        let change: (tool: String, outcome: ToolOutcome?) = ("run_tab_statements", Samples.changeInATab)
        var reads = Samples.reads([
            ("run_sql", Samples.rows(100, hasMore: true)), ("run_sql", Samples.rows(42)), change, change,
            ("run_sql", .failed("no")), ("run_sql", .denied), ("run_sql", nil),
        ])
        reads.hasUnlistedCalls = true
        let steps = [AIWorkStep(narration: "Counting the open orders.", actions: reads.calls.map { AIToolAction($0) })]
        try await write("on-screen", TurnView(turn: AITurn(
            role: .assistant, text: "There are 42 open orders, most of them from this week.", workSteps: steps, hadToolCall: true,
            workDuration: 3_661, workStartedAt: Samples.day, reads: reads
        )))
    }

    /// Its end, with the line for what is not in it.
    @Test func many() async throws {
        let reads = Samples.reads(Array(repeating: ("run_sql", Samples.rows(1)), count: 52))
        try await write("many", prepare: { view in
            let scroll = try #require(ViewSnapshot.scrollView(in: view)), document = try #require(scroll.documentView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: document.frame.height - scroll.contentView.bounds.height))
            scroll.reflectScrolledClipView(scroll.contentView)
        }, ScrollView { list(reads) })
    }

    @Test func notes() async throws {
        try await write("none", turn(AnswerReads()))
        try await write("earlier-version", turn(nil))
        try await write("question", TurnView(
            turn: AITurn(role: .assistant, text: "Which database?", reads: AnswerReads(isNoAnswer: true))
        ))
        var other = Samples.afterAQuestion
        other.hasUnlistedCalls = true
        try await write("notes", turn(other))
    }
}
