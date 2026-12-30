import BerryCore
import BerryDriverKit
import BerryDriverTestKit
import BerryStore
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

/// Answers, and reasons to set findings aside, from the field to the store.
/// `DriverRegistry` is shared, so these run one after another.
@MainActor
@Suite("Answers to findings", .serialized, .oneKeyboard)
struct FindingAnswerTests {
    private struct Refused: LocalizedError {
        var errorDescription: String? { "the store is locked" }
    }

    /// Takes what the screen saves in place of a store.
    @MainActor
    private final class Kept {
        var drafts: [FindingAnswerEditor.Draft] = []
        var conflicts: [AnnotationMerge.Conflict] = []
        var failure: (any Error)?
        /// How many texts another window has changed since.
        var staying = 0
        private(set) var undone: [[SchemaAnnotations.Reversal]] = []

        func model(_ report: FindingsReport) async -> FindingsModel {
            var work = FindingAnswerEditor.Work()
            work.save = { draft in
                if let failure = self.failure { throw failure }
                self.drafts.append(draft)
                let steps = draft.items.map {
                    SchemaAnnotations.Reversal(place: $0.finding.place, field: .finding($0.finding.check), left: nil, former: draft.seen)
                }
                return (self.conflicts, Array(steps.dropFirst(self.conflicts.count)))
            }
            work.putBack = { steps in
                if let failure = self.failure { throw failure }
                self.undone.append(steps)
                return self.staying
            }
            let model = FindingsModel(answers: FindingAnswerEditor(work: work))
            await model.load { _ in report }
            return model
        }
    }

    private static func open(_ finding: Finding) -> FindingsReport.Item { FindingsReport.Item(finding: finding) }

    private static func suggested(_ finding: Finding) throws -> FindingsReport.Item {
        var entry = try #require(FoundThings.answered(finding, "Perhaps a log").answer).entry
        entry.state = .suggested
        return FindingsReport.Item(finding: finding, answer: FindingAnswer(entry: entry, status: .suggested))
    }

    // MARK: The field

    @Test func setAsideNeedsAReason() async throws {
        let item = Self.open(FoundThings.withoutKey("logs")), kept = Kept(), model = await kept.model(FoundThings.report([item]))
        model.write(about: [item], setsAside: true)
        for blank in ["", " \n "] {
            model.answers.text = blank
            #expect(model.answers.draft?.canSave == false && model.answers.unsaved == nil)
            model.answers.save()
            await model.answers.saving?.value
        }
        #expect(kept.drafts.isEmpty)
        model.answers.text = " A log "
        #expect(model.answers.draft?.canSave == true)
        model.answers.save()
        await model.answers.saving?.value
        #expect(kept.drafts.map(\.words) == ["A log"] && kept.drafts.map(\.setsAside) == [true])
    }

    @Test func oneReasonForAGroupIsOneSave() async throws {
        let items = (1...14).map { Self.open(FoundThings.withoutKey(String(format: "t%02d", $0))) }
        let kept = Kept(), model = await kept.model(FoundThings.report(items))
        model.setOpen(.check(.noPrimaryKey), true)
        let heading = try firstHeading(model)
        #expect(FindingsText.setAllAside(heading) == "Set Aside All 14…")
        model.write(about: heading.withoutText, setsAside: true)
        model.answers.text = "Copies of another system"
        model.answers.save()
        await model.answers.saving?.value
        #expect(kept.drafts.count == 1 && kept.drafts.first?.items.map(\.id) == items.map(\.id))
        #expect(kept.drafts.first?.seen == nil)
    }

    private func firstHeading(_ model: FindingsModel) throws -> FindingsModel.Heading {
        guard case .heading(let heading)? = model.sections.first?.rows.first else { throw Refused() }
        return heading
    }

    /// The reason would take the place of words that nobody sees in the line.
    @Test func aReasonForAGroupReplacesNoText() async throws {
        let moved = FoundThings.withoutKey("d"), plain = ["a", "b"].map { Self.open(FoundThings.withoutKey($0)) }
        let lost = try #require(FoundThings.answered(FoundThings.withoutKey("old"), "Only a log").answer).entry
        let report = FoundThings.report(
            plain + [try Self.suggested(FoundThings.withoutKey("c")), Self.open(moved)], noLongerFound: [(entry: lost, candidate: moved)]
        )
        let model = await Kept().model(report)
        model.setOpen(.check(.noPrimaryKey), true)
        let heading = try firstHeading(model)
        #expect(heading.count == 4 && heading.withoutText.map(\.id) == plain.map(\.id))
        #expect(FindingsText.setAllAside(heading) == "Set Aside the 2 without an Answer…")
        #expect(model.offers == [moved.id: lost])
    }

    /// The words of a suggestion become those of the person.
    @Test func aSuggestionIsSavedAsItStands() async throws {
        let item = try Self.suggested(FoundThings.withoutKey("logs")), kept = Kept(), model = await kept.model(FoundThings.report([item]))
        model.write(about: [item], setsAside: false)
        #expect(model.answers.text == "Perhaps a log" && model.answers.unsaved == nil)
        #expect(model.answers.draft?.canSave == true)
        // The same words of a person are saved again only with another meaning.
        let answered = FoundThings.answered(FoundThings.withoutKey("logs"), "A log")
        #expect(!FindingAnswerEditor.Draft([answered], setsAside: false).canSave)
        #expect(FindingAnswerEditor.Draft([answered], setsAside: true).canSave)
    }

    /// Return opens a finding, and then its text.
    @Test func theKeyboardReachesTheAnswer() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), row = FindingsModel.RowID.finding(item.id)
        let aside = FoundThings.answered(FoundThings.nearLimit("bills"), "Enough for years", setAside: true)
        let model = await Kept().model(FoundThings.report([item, aside]))
        #expect(model.activate(row) && model.isOpen(row) && model.answers.draft == nil)
        #expect(model.activate(row) && model.isOpen(row) && model.answers.draft != nil)
        #expect(model.answers.draft?.row == row && model.answers.draft?.setsAside == false)
        // A reason that is being typed does not become an answer.
        model.write(about: [item], setsAside: true)
        model.answers.text = "Enough for"
        #expect(model.activate(row) && model.answers.draft?.setsAside == true && model.answers.text == "Enough for")
        model.answers.drop()
        #expect(model.answers.draft == nil)

        model.filter = .setAside
        let other = FindingsModel.RowID.finding(aside.id)
        #expect(model.activate(other) && model.activate(other))
        #expect(model.answers.draft?.setsAside == true && model.answers.text == "Enough for years")
        // The menu of a row goes by what is selected.
        #expect(model.item(aside.id)?.id == aside.id && model.item(FoundThings.withoutKey("gone").id) == nil)
        #expect(model.heading(for: .noPrimaryKey) == nil)
    }

    /// The person can be typing elsewhere by the time that the list is read.
    @Test func onlyThePersonEndsTheTyping() async throws {
        let items = ["a", "b"].map { Self.open(FoundThings.withoutKey($0)) }, kept = Kept()
        let model = await kept.model(FoundThings.report(items)), editor = model.answers
        model.write(about: [items[0]], setsAside: false)
        editor.drop()
        #expect(editor.timesDone == 1 && editor.timesAskedFor == 0)
        model.write(about: [items[0]], setsAside: false)
        editor.text = "A log"
        // The same field once more, and another one, which has the keyboard.
        model.write(about: [items[0]], setsAside: false)
        #expect(editor.timesAskedFor == 1)
        model.write(about: [items[1]], setsAside: false)
        await editor.saving?.value
        #expect(editor.timesDone == 1 && editor.draft?.row == .finding(items[1].id))
        editor.text = "An archive"
        editor.save()
        await editor.saving?.value
        #expect(editor.timesDone == 2 && editor.draft?.isSaved == true)
        await model.load { _ in FoundThings.report([Finding]()) }
        #expect(editor.timesDone == 2 && editor.draft == nil)
        model.write(about: [items[0]], setsAside: false)
        editor.discard()
        #expect(editor.timesDone == 2 && editor.draft == nil)
    }

    /// The next field can be open by then, with nothing typed in it.
    @Test func undoGivesTheKeyboardBack() async throws {
        let items = ["a", "b"].map { Self.open(FoundThings.withoutKey($0)) }
        let model = await Kept().model(FoundThings.report(items)), editor = model.answers
        model.write(about: [items[0]], setsAside: false)
        editor.text = "A log"
        editor.save()
        await editor.saving?.value
        model.write(about: [items[1]], setsAside: false)
        #expect(editor.timesDone == 1 && editor.draft?.row == .finding(items[1].id))
        editor.undo()
        await editor.saving?.value
        #expect(editor.timesDone == 2 && editor.draft == nil)
    }

    /// The heading of the group would otherwise close.
    @Test func returnLeadsBackToTheReasonOfAGroup() async throws {
        let items = ["a", "b"].map { Self.open(FoundThings.withoutKey($0)) }, row = FindingsModel.RowID.check(.noPrimaryKey)
        let model = await Kept().model(FoundThings.report(items)), editor = model.answers
        model.write(about: items, setsAside: true)
        editor.text = "Test data"
        for times in 1...2 {
            #expect(model.activate(row) && model.isOpen(row) && editor.timesAskedFor == times)
        }
        #expect(editor.text == "Test data" && editor.draft?.setsAside == true)
        editor.drop()
        #expect(model.activate(row) && !model.isOpen(row))
    }

    /// A text of AppKit. SwiftUI need not hear that this one has the
    /// keyboard.
    private struct Editor: NSViewRepresentable {
        func makeNSView(context: Context) -> NSTextView { NSTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 600)) }
        func updateNSView(_ view: NSTextView, context: Context) {}
    }

    /// The list in a window as in the app, with an editor beside it.
    @MainActor
    private struct Screen {
        let model: FindingsModel
        let window: NSWindow

        init(_ model: FindingsModel, _ report: FindingsReport, height: CGFloat) {
            self.model = model
            let list = FindingsView(
                model: model, schema: .checked, key: 0, load: { _ in report },
                loadQueries: { InsightsReport(insights: [], workloadSkipped: nil, queries: 0, queriesRead: 0) }, onReveal: { _ in },
                onOpenSQL: { _ in }, onDismissQuery: { _ in }, onBringBackQuery: { _ in }, onClose: {}
            )
            window = WorkspacePanes.openWindow(
                HStack(spacing: 0) {
                    list
                    Editor().frame(width: 200)
                }, size: CGSize(width: 900, height: height)
            )
        }

        var views: [NSView] {
            func views(in view: NSView?) -> [NSView] { (view?.subviews ?? []).flatMap { [$0] + views(in: $0) } }
            return views(in: window.contentView)
        }

        /// Whether the field has it. The editor beside the list is a text too,
        /// and has the keyboard of a new window.
        var fieldHasKeyboard: Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true && model.answers.keyboard == .here }

        /// What the model says of the keyboard, and who has it.
        var keyboard: String { "\(model.answers.keyboard), \(window.firstResponder.map { "\(type(of: $0))" } ?? "nothing")" }

        func settle() async throws {
            for _ in 0..<10 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func pressReturnInTheList() async throws {
            let list = try #require(views.first { $0 is NSTableView })
            window.makeFirstResponder(list)
            try await settle()
            try WorkspacePanes.press("\r", code: 36, in: window)
            try await settle()
        }

        /// A machine with much to do needs longer.
        func waitForTheKeyboard() async throws {
            for _ in 0..<10 where !fieldHasKeyboard { try await settle() }
        }
    }

    /// The line with the field opens below the row, which can be the last one
    /// in sight.
    @Test func theFieldOfEachRowComesInSight() async throws {
        let items = (10..<30).map { Self.open(FoundThings.withoutKey("t\($0)")) }, report = FoundThings.report(items)
        let model = await Kept().model(report), screen = Screen(model, report, height: 300)
        defer { screen.window.close() }
        model.setOpen(.check(.noPrimaryKey), true)
        try await screen.settle()
        for item in items.prefix(12) {
            let row = FindingsModel.RowID.finding(item.id), name = item.finding.table.name
            model.selection = row
            try await screen.settle()
            try await screen.pressReturnInTheList()
            #expect(model.isOpen(row) && model.answers.draft == nil, "\(name)")
            // The person looks at another part of the list in between.
            let list = try #require(screen.views.lazy.compactMap { $0 as? NSTableView }.first)
            list.scrollRowToVisible(item.id == items[0].id ? list.numberOfRows - 1 : 0)
            try await screen.pressReturnInTheList()
            try await screen.waitForTheKeyboard()
            // A window that another test opens meanwhile can take the keyboard.
            for _ in 0..<5 where !screen.fieldHasKeyboard {
                model.answers.drop()
                try await screen.pressReturnInTheList()
                try await screen.waitForTheKeyboard()
            }
            #expect(model.answers.draft?.row == row && screen.fieldHasKeyboard, "\(name), \(screen.keyboard)")
            // With what is below the field, "Save" too. The list can still be on
            // its way there when the field has the keyboard.
            func isWhole() -> Bool {
                let line = (screen.window.firstResponder as? NSView).map(list.row(for:)) ?? -1
                return line >= 0 && list.visibleRect.insetBy(dx: 0, dy: -1).contains(list.rect(ofRow: line))
            }
            for _ in 0..<10 where !isWhole() { try await screen.settle() }
            #expect(isWhole(), "\(name), \(screen.keyboard), \(list.visibleRect)")
            model.answers.drop()
            model.setOpen(row, false)
        }
    }

    /// Return and the way of the keyboard.
    @Test func theKeyboardGoesToTheFieldAndBack() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), row = FindingsModel.RowID.finding(item.id)
        let report = FoundThings.report([item]), model = await Kept().model(report)
        let screen = Screen(model, report, height: 600), window = screen.window
        defer { window.close() }
        func returnLeadsToTheField(_ time: String) async throws {
            let asked = model.answers.timesAskedFor, isThere = model.answers.draft != nil
            try await screen.pressReturnInTheList()
            try await screen.waitForTheKeyboard()
            #expect(model.answers.draft?.row == row && model.answers.timesAskedFor == asked + (isThere ? 1 : 0), "Return, \(time)")
            let responder = window.firstResponder.map { "\(type(of: $0))" } ?? "nothing"
            #expect(screen.fieldHasKeyboard, "The keyboard, \(time): \(responder)")
        }
        try await screen.settle()
        model.selection = row
        try await screen.pressReturnInTheList()
        #expect(model.isOpen(row) && model.answers.draft == nil)
        try await returnLeadsToTheField("the field opens")
        try await returnLeadsToTheField("the field is there already")
        // The menu of the row asks for the field that has the keyboard.
        model.answers.keyWindow = { window }
        let asked = model.answers.timesAskedFor, field = window.firstResponder
        model.write(about: [item], setsAside: false)
        try await screen.settle()
        #expect(model.answers.timesAskedFor == asked && window.firstResponder === field)
        model.answers.text = "It is replaced in May"
        // A search takes the row away, and the field comes back above the list
        // while the person types in the search.
        model.search = "orders"
        try await screen.settle()
        let fields = screen.views.compactMap { $0 as? NSTextField }
        let filter = try #require(fields.first { $0.isEditable && $0.stringValue == "orders" })
        window.makeFirstResponder(filter)
        try await screen.settle()
        model.search = "bills"
        try await screen.settle()
        #expect(model.strayDraft != nil && window.firstResponder === filter.currentEditor())
        model.search = "orders"
        try await screen.settle()
        #expect(model.strayDraft == nil && window.firstResponder === filter.currentEditor())
        model.search = ""
        model.selection = row
        try await screen.settle()
        try await returnLeadsToTheField("after a search")
        // The person goes on in an editor beside the list, and the field
        // comes back above it and in it.
        let editor = try #require(screen.views.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        window.makeFirstResponder(editor)
        try await screen.settle()
        for search in ["bills", ""] {
            model.search = search
            try await screen.settle()
            let state = "search: \(search), \(model.answers.keyboard), \(String(describing: window.firstResponder))"
            #expect((model.strayDraft == nil) == search.isEmpty && window.firstResponder === editor, "\(state)")
        }
        // "Answer" in the menu of the row, while its field is in sight.
        model.write(about: [item], setsAside: false)
        try await screen.waitForTheKeyboard()
        #expect(screen.fieldHasKeyboard, "the menu, after an editor")
        window.makeFirstResponder(editor)
        try await screen.settle()
        model.selection = row
        try await screen.settle()
        try await returnLeadsToTheField("after an editor")
        #expect(model.answers.text == "It is replaced in May")
        model.answers.save()
        await model.answers.saving?.value
        try await screen.settle()
        #expect(model.answers.draft?.isSaved == true && window.firstResponder is NSTableView)
        // By now the person can be anywhere else in the window.
        window.makeFirstResponder(nil)
        await model.load { _ in FoundThings.report([FoundThings.answered(item.finding, "It is replaced in May")]) }
        try await screen.settle()
        #expect(model.answers.draft == nil && window.firstResponder === window)
    }

    /// SwiftUI can hear late that an editor of AppKit took the keyboard, as on
    /// a machine with much to do. The field had it last by then.
    @Test func aFieldThatComesBackLeavesTheKeyboardToAnEditor() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), report = FoundThings.report([item]), model = await Kept().model(report)
        let screen = Screen(model, report, height: 600), window = screen.window
        defer { window.close() }
        try await screen.settle()
        model.write(about: [item], setsAside: false)
        try await screen.waitForTheKeyboard()
        #expect(screen.fieldHasKeyboard)
        model.answers.text = "It is replaced in May"
        let editor = try #require(screen.views.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        window.makeFirstResponder(editor)
        try await screen.settle()
        for search in ["bills", ""] {
            model.answers.keyboard = .here
            model.search = search
            try await screen.settle()
            let state = "search: \(search), \(model.answers.keyboard), \(String(describing: window.firstResponder))"
            #expect((model.strayDraft == nil) == search.isEmpty && window.firstResponder === editor, "\(state)")
        }
    }

    /// The field has the keyboard already when it is asked for once more, and
    /// comes back later while the person types in an editor.
    @Test func aFieldThatWasAskedForTwiceLeavesTheKeyboardToAnEditor() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), report = FoundThings.report([item]), model = await Kept().model(report)
        let screen = Screen(model, report, height: 600), window = screen.window
        defer { window.close() }
        try await screen.settle()
        for asked in 0...1 {
            model.write(about: [item], setsAside: false)
            try await screen.waitForTheKeyboard()
            #expect(screen.fieldHasKeyboard && model.answers.timesAskedFor == asked)
        }
        model.answers.text = "It is replaced in May"
        let editor = try #require(screen.views.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        window.makeFirstResponder(editor)
        try await screen.settle()
        for search in ["bills", ""] {
            model.search = search
            try await screen.settle()
            let state = "search: \(search), \(model.answers.keyboard), \(String(describing: window.firstResponder))"
            #expect((model.strayDraft == nil) == search.isEmpty && window.firstResponder === editor, "\(state)")
        }
    }

    /// The row goes with a search and comes back with the end of it. Nobody has
    /// the keyboard in between, so it stays with what is being typed.
    @Test func theKeyboardGoesAlongWithTheField() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), report = FoundThings.report([item]), model = await Kept().model(report)
        let screen = Screen(model, report, height: 600), window = screen.window
        defer { window.close() }
        try await screen.settle()
        model.write(about: [item], setsAside: false)
        try await screen.waitForTheKeyboard()
        #expect(screen.fieldHasKeyboard, "\(screen.keyboard)")
        model.answers.text = "It is replaced in May"
        for search in ["bills", "", "bills", ""] {
            model.search = search
            try await screen.settle()
            try await screen.waitForTheKeyboard()
            #expect((model.strayDraft == nil) == search.isEmpty && screen.fieldHasKeyboard, "search: \(search), \(screen.keyboard)")
        }
    }

    /// The row goes before SwiftUI can hear that the editor took the keyboard.
    @Test func anEditorKeepsTheKeyboardWhenTheRowGoesAtOnce() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), report = FoundThings.report([item]), model = await Kept().model(report)
        let screen = Screen(model, report, height: 600), window = screen.window
        defer { window.close() }
        try await screen.settle()
        model.write(about: [item], setsAside: false)
        try await screen.waitForTheKeyboard()
        #expect(screen.fieldHasKeyboard, "\(screen.keyboard)")
        model.answers.text = "It is replaced in May"
        let editor = try #require(screen.views.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        window.makeFirstResponder(editor)
        for search in ["bills", "", "bills", ""] {
            model.search = search
            try await screen.settle()
            #expect((model.strayDraft == nil) == search.isEmpty && window.firstResponder === editor, "search: \(search), \(screen.keyboard)")
        }
    }

    /// To where no text is typed, and back by a click.
    @Test func theFieldKnowsWhereAPersonPutTheKeyboard() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), report = FoundThings.report([item]), model = await Kept().model(report)
        let screen = Screen(model, report, height: 600), window = screen.window
        defer { window.close() }
        try await screen.settle()
        model.write(about: [item], setsAside: false)
        try await screen.waitForTheKeyboard()
        #expect(screen.fieldHasKeyboard, "\(screen.keyboard)")
        model.answers.text = "It is replaced in May"
        let list = try #require(screen.views.first { $0 is NSTableView })
        window.makeFirstResponder(list)
        for search in ["bills", ""] {
            try await screen.settle()
            #expect(!(window.firstResponder is NSTextView) && model.answers.keyboard == .elsewhere, "\(search), \(screen.keyboard)")
            model.search = search
        }
        try await screen.settle()
        #expect(!(window.firstResponder is NSTextView), "\(screen.keyboard)")
        let field = try #require(screen.views.compactMap { $0 as? NSTextField }.first { $0.isEditable && $0.stringValue == model.answers.text })
        window.makeFirstResponder(field)
        try await screen.settle()
        #expect(screen.fieldHasKeyboard, "\(screen.keyboard)")
    }

    /// A field that gets the keyboard selects all of its text, and the next
    /// letter would replace the answer.
    @Test func typingGoesOnBehindWhatIsThereWhenTheFieldComesBack() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), report = FoundThings.report([item]), model = await Kept().model(report)
        let screen = Screen(model, report, height: 600), window = screen.window
        defer { window.close() }
        func type(_ letters: String) async throws {
            try await screen.waitForTheKeyboard()
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.insertText(letters, replacementRange: NSRange(location: NSNotFound, length: 0))
            try await screen.settle()
        }
        try await screen.settle()
        model.write(about: [item], setsAside: false)
        try await screen.settle()
        try await type("In")
        for (search, letters) in [("bills", " M"), ("", "ay")] {
            model.search = search
            try await screen.settle()
            try await type(letters)
        }
        #expect(model.answers.text == "In May")
    }

    @MainActor @Observable
    fileprivate final class Typed {
        var text = ""
        var isSaving = false
        var timesAskedFor = 0
        /// Without one the field always takes the keyboard.
        @ObservationIgnored var keyboard: TypedTextField.Keyboard?
        @ObservationIgnored var keys: [String] = []
    }

    fileprivate struct TypedView: View {
        @Bindable var typed: Typed
        var body: some View {
            TypedTextField(
                title: "Name", label: "Name", text: $typed.text, font: .callout, isDisabled: typed.isSaving, isSaving: typed.isSaving,
                keyboard: typed.keyboard.map { last in Binding(get: { typed.keyboard ?? last }, set: { typed.keyboard = $0 }) },
                timesAskedFor: typed.timesAskedFor, failure: nil, onSave: { typed.keys.append("save") }, onCancel: { typed.keys.append("cancel") },
                onTab: { typed.keys.append("next") }
            )
        }
    }

    /// A line that a list uses again can hear of a request late, when the
    /// person types elsewhere already.
    @Test func aRequestThatWasServedGivesNoKeyboard() async throws {
        let typed = Typed()
        typed.keyboard = .elsewhere
        let window = WorkspacePanes.openWindow(TypedView(typed: typed), size: CGSize(width: 400, height: 200))
        defer { window.close() }
        for (keyboard, isGiven) in [(TypedTextField.Keyboard.elsewhere, false), (.askedFor, true)] {
            window.makeFirstResponder(nil)
            for _ in 0..<20 { try await Task.sleep(for: .milliseconds(20)) }
            typed.keyboard = keyboard
            typed.timesAskedFor += 1
            for _ in 0..<20 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect((window.firstResponder is NSTextView) == isGiven && typed.keyboard == (isGiven ? .here : .elsewhere))
        }
    }

    /// Of an answer, which keeps where the keyboard was, and of a name.
    @Test(arguments: [TypedTextField.Keyboard.askedFor, nil])
    func theKeysReachTheFieldThatWasGivenTheKeyboard(_ keyboard: TypedTextField.Keyboard?) async throws {
        let typed = Typed()
        typed.keyboard = keyboard
        let window = WorkspacePanes.openWindow(TypedView(typed: typed), size: CGSize(width: 400, height: 200))
        defer { window.close() }
        func settle() async throws {
            for _ in 0..<20 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await settle()
        // It is disabled while a save runs that fails.
        for isAfterSave in [false, true] {
            if isAfterSave {
                typed.isSaving = true
                try await settle()
                #expect(!(window.firstResponder is NSTextView))
                typed.isSaving = false
                try await settle()
            }
            #expect(window.firstResponder is NSTextView, "after a save: \(isAfterSave), \(String(describing: window.firstResponder))")
            typed.keys = []
            for (characters, code) in [("\t", 48), ("\r", 36), ("\u{1b}", 53)] as [(String, UInt16)] {
                try WorkspacePanes.press(characters, code: code, in: window)
                try await settle()
            }
            #expect(typed.keys == ["next", "save", "cancel"], "after a save: \(isAfterSave)")
        }
    }

    /// Out of sight the line is in no window, and nothing can have the keyboard
    /// there. The person who asks for the field typed in an editor before.
    @Test func aFieldOutOfSightGetsTheKeyboardOnceItIsThere() async throws {
        let items = (10..<40).map { Self.open(FoundThings.withoutKey("t\($0)")) }, report = FoundThings.report(items)
        let model = await Kept().model(report), screen = Screen(model, report, height: 300), window = screen.window
        defer { window.close() }
        model.setOpen(.check(.noPrimaryKey), true)
        try await screen.settle()
        model.write(about: [items[0]], setsAside: false)
        try await screen.waitForTheKeyboard()
        #expect(screen.fieldHasKeyboard, "\(screen.keyboard)")
        model.answers.text = "A log"
        let editor = try #require(screen.views.compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor })
        window.makeFirstResponder(editor)
        try await screen.settle()
        let list = try #require(screen.views.lazy.compactMap { $0 as? NSTableView }.first)
        list.scrollRowToVisible(list.numberOfRows - 1)
        try await screen.settle()
        #expect(window.firstResponder === editor, "\(screen.keyboard)")
        model.write(about: [items[0]], setsAside: false)
        try await screen.waitForTheKeyboard()
        #expect(screen.fieldHasKeyboard, "\(screen.keyboard)")
        #expect(model.answers.text == "A log")
    }

    /// The filter, a closed row and a reading without the finding all take its
    /// row away.
    @Test func whatIsTypedStaysInSight() async throws {
        let item = Self.open(FoundThings.nearLimit("orders")), row = FindingsModel.RowID.finding(item.id)
        let model = await Kept().model(FoundThings.report([item]))
        model.setOpen(row, true)
        model.write(about: [item], setsAside: false)
        #expect(model.selection == row)
        model.setOpen(row, false)
        #expect(model.strayDraft == nil, "nothing is typed")
        model.answers.text = "The importer"
        #expect(model.strayDraft != nil)
        model.setOpen(row, true)
        #expect(model.strayDraft == nil)
        model.filter = .answered
        #expect(model.strayDraft != nil)
        model.filter = .open
        await model.load { _ in FoundThings.report([Finding]()) }
        #expect(model.strayDraft?.text == "The importer")
        model.reset()
        #expect(model.answers.draft == nil)
    }

    /// "Answer" and "Set Aside…" of one finding share the field.
    @Test func theOtherButtonKeepsWhatIsTyped() async throws {
        let item = Self.open(FoundThings.withoutKey("logs")), kept = Kept(), model = await kept.model(FoundThings.report([item]))
        model.setOpen(.check(.noPrimaryKey), true)
        model.write(about: [item], setsAside: false)
        model.answers.text = "Only a log"
        model.write(about: [item], setsAside: true)
        #expect(model.answers.text == "Only a log" && model.answers.draft?.setsAside == true && !model.answers.isSaving)
        #expect(model.selection == .finding(item.id) && model.isOpen(.finding(item.id)))
        model.answers.save()
        await model.answers.saving?.value
        #expect(kept.drafts.map(\.setsAside) == [true] && kept.drafts.map(\.words) == ["Only a log"])
        // It is in the store, and the list does not have it yet.
        model.write(about: [item], setsAside: false)
        #expect(model.answers.draft?.isSaved == true && model.answers.draft?.setsAside == true)
    }

    /// The next field opens after the save, and its row with it.
    @Test func theNextFieldOpensInSight() async throws {
        let items = ["a", "b", "c"].map { Self.open(FoundThings.withoutKey($0)) }, kept = Kept()
        let model = await kept.model(FoundThings.report(items)), editor = model.answers
        model.setOpen(.check(.noPrimaryKey), true)
        model.write(about: [items[0]], setsAside: false)
        editor.text = "A log"
        model.write(about: [items[1]], setsAside: true)
        await editor.saving?.value
        #expect(editor.draft?.row == .finding(items[1].id) && model.isOpen(.finding(items[1].id)))
        #expect(model.selection == .finding(items[1].id))
        // One reason for all leaves out the one that was just answered.
        editor.text = "Test data"
        model.write(about: items, setsAside: true)
        await editor.saving?.value
        #expect(editor.draft?.items.map(\.id) == [items[0].id, items[2].id] && editor.draft?.row == .check(.noPrimaryKey))
        // Nothing is left to open.
        editor.drop()
        model.write(about: [items[0]], setsAside: false)
        editor.text = "A log"
        model.write(about: [items[0], items[0]], setsAside: true)
        await editor.saving?.value
        #expect(editor.draft?.row == .finding(items[0].id) && editor.draft?.isSaved == true)
    }

    @Test func returnClosesAFieldWithoutAChange() async throws {
        let item = FoundThings.answered(FoundThings.withoutKey("logs"), "Only a log", setAside: true), kept = Kept()
        let model = await kept.model(FoundThings.report([item])), editor = model.answers
        model.write(about: [item], setsAside: true)
        editor.save()
        #expect(editor.draft == nil && !editor.isSaving)
        // An emptied field removes nothing, and says where that is done.
        model.write(about: [item], setsAside: true)
        editor.text = " "
        editor.save()
        #expect(editor.draft != nil && editor.failure?.contains("Open Again…") == true && kept.drafts.isEmpty)
        editor.text = "A log"
        #expect(editor.failure == nil)
    }

    @Test func whatWasDoneCanBeUndone() async throws {
        let items = (1...3).map { Self.open(FoundThings.withoutKey("t\($0)")) }, kept = Kept()
        let model = await kept.model(FoundThings.report(items)), editor = model.answers
        model.write(about: items, setsAside: true)
        editor.text = "Test data"
        editor.save()
        await editor.saving?.value
        #expect(editor.done.map { FindingsText.done($0) } == "Set aside: 3" && editor.note == nil && editor.canUndo)
        editor.listWasRead()
        // What is typed can be about one of them.
        model.write(about: [items[0]], setsAside: false)
        editor.text = "A log"
        #expect(!editor.canUndo)
        editor.undo()
        #expect(kept.undone.isEmpty && !editor.isSaving)
        editor.drop()
        // The way back stays when it fails.
        kept.failure = Refused()
        editor.undo()
        await editor.saving?.value
        #expect(editor.note == "the store is locked" && editor.done?.count == 3)
        (kept.failure, kept.staying) = (nil, 1)
        editor.undo()
        await editor.saving?.value
        #expect(kept.undone.map(\.count) == [3] && editor.done == nil)
        #expect(editor.note == "Texts that stay, because another window changed them meanwhile: 1")
        model.reset()
        #expect(editor.note == nil)
    }

    /// The same words were meant as a reason, and the other window replaced
    /// them, so the field has the last copy.
    @Test func wordsInAConflictAreNotDropped() async throws {
        let finding = FoundThings.withoutKey("logs"), item = FoundThings.answered(finding, "Only a log"), kept = Kept()
        let other = try #require(FoundThings.answered(finding, "An archive").answer).entry
        let next = Self.open(FoundThings.withoutKey("visits"))
        let model = await kept.model(FoundThings.report([item, next])), editor = model.answers
        model.write(about: [item], setsAside: true)
        #expect(editor.unsaved == nil && editor.canUndo && editor.canBringBack)
        kept.conflicts = [AnnotationMerge.Conflict(mine: other, theirs: other)]
        editor.save()
        await editor.saving?.value
        #expect(editor.conflict != nil && editor.unsaved != nil && !editor.canUndo && !editor.canBringBack)
        // The field of another finding waits for the choice.
        model.write(about: [next], setsAside: false)
        await editor.saving?.value
        #expect(editor.text == "Only a log" && editor.conflict != nil)
        #expect(await !editor.saveAndWait())
        editor.takeOther()
        #expect(editor.unsaved == nil && editor.typedBefore.map(\.text) == ["Only a log"])
    }

    /// The other window is right now and then, and the words are not lost.
    @Test func whatWasTypedCanBeBroughtBack() async throws {
        let finding = FoundThings.withoutKey("logs"), item = Self.open(finding), kept = Kept()
        let other = try #require(FoundThings.answered(finding, "An archive").answer).entry
        let model = await kept.model(FoundThings.report([item])), editor = model.answers
        for row in [FindingsModel.RowID.check(.noPrimaryKey), .finding(item.id)] { model.setOpen(row, true) }
        kept.conflicts = [AnnotationMerge.Conflict(mine: other, theirs: other)]
        model.write(about: [item], setsAside: true)
        editor.text = "Only a log"
        editor.save()
        await editor.saving?.value
        #expect(editor.conflict != nil && model.strayDraft == nil)
        // The question stays in sight, too.
        model.filter = .answered
        #expect(model.strayDraft != nil)
        model.filter = .open
        editor.takeOther()
        #expect(editor.draft == nil && editor.unsaved == nil && editor.typedBefore.map(\.text) == ["Only a log"])
        #expect(model.strayTyped.isEmpty)

        // The finding has the other text by now, and left this list.
        let answered = FoundThings.answered(finding, "An archive")
        await model.load { _ in FoundThings.report([answered]) }
        #expect(model.strayTyped.count == 1)
        kept.conflicts = []
        model.bringBack(try #require(editor.typedBefore.first))
        #expect(editor.typedBefore.isEmpty && editor.text == "Only a log" && editor.draft?.setsAside == true)
        #expect(editor.draft?.seen?.value == "An archive" && editor.unsaved != nil)
        editor.save()
        await editor.saving?.value
        #expect(kept.drafts.last?.words == "Only a log")
    }

    @Test func aFailureKeepsWhatWasTyped() async throws {
        let items = ["a", "b"].map { Self.open(FoundThings.withoutKey($0)) }, kept = Kept()
        let model = await kept.model(FoundThings.report(items)), editor = model.answers
        kept.failure = Refused()
        model.write(about: [items[0]], setsAside: false)
        editor.text = "A log"
        editor.save()
        await editor.saving?.value
        #expect(editor.failure == "the store is locked" && editor.text == "A log" && editor.note == nil)
        // Going on to another one saves it first.
        model.write(about: [items[1]], setsAside: false)
        await editor.saving?.value
        #expect(editor.draft?.row == .finding(items[0].id) && editor.note == "the store is locked")
        kept.failure = nil
        model.write(about: [items[1]], setsAside: false)
        await editor.saving?.value
        #expect(kept.drafts.map(\.words) == ["A log"])
        #expect(editor.draft?.row == .finding(items[1].id) && editor.text.isEmpty)
    }

    @Test func theNextFindingIsSelectedAfterAnAnswer() async throws {
        let findings = ["a", "b", "c"].map { FoundThings.withoutKey($0) }, model = await Kept().model(FoundThings.report(findings))
        model.setOpen(.check(.noPrimaryKey), true)
        model.write(about: [Self.open(findings[1])], setsAside: false)
        model.answers.text = "A log"
        model.answers.save()
        await model.answers.saving?.value
        // Until the list has it, the field shows what was saved.
        #expect(model.answers.draft?.isSaved == true && model.answers.unsaved == nil)
        let answered = FoundThings.answered(findings[1], "A log")
        await model.load { _ in FoundThings.report([Self.open(findings[0]), answered, Self.open(findings[2])]) }
        #expect(model.answers.draft == nil && model.selection == .finding(findings[2].id))
        await model.load { _ in FoundThings.report([Self.open(findings[0]), answered]) }
        #expect(model.selection == .finding(findings[0].id))
    }

    // MARK: In the store

    private func exec(_ sql: String, in workspace: WorkspaceViewModel) async throws {
        let session = try #require(workspace.session)
        for try await _ in session.connection.execute(sql) {}
    }

    /// `logs` and `events` have no primary key.
    private func withLogs(_ body: (UnsavedWorkFixture, FindingsModel) async throws -> Void) async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace, answers = AnnotationAnswers()
            defer { answers.forget() }
            try answers.use(in: workspace)
            try await fixture.connect(try await fixture.profile("shop"))
            try await exec("CREATE TABLE logs (msg TEXT NOT NULL)", in: workspace)
            try await exec("CREATE TABLE events (msg TEXT)", in: workspace)
            await workspace.refreshSchemaAndWait()
            await workspace.statisticsRefresh?.value
            let model = workspace.findingsModel
            await read(workspace)
            #expect(model.report?.items.map(\.finding.table.name) == ["events", "logs"])
            try await body(fixture, model)
        }
    }

    private func read(_ workspace: WorkspaceViewModel) async {
        await workspace.findingsModel.load { try await workspace.findings(isWhole: $0) }
    }

    private func item(_ table: String, _ model: FindingsModel) throws -> FindingsReport.Item {
        try #require(model.report?.items.first { $0.finding.table.name == table && $0.finding.check == .noPrimaryKey })
    }

    private func stored(_ workspace: WorkspaceViewModel) async throws -> [SchemaAnnotation] {
        try #require(try await workspace.annotations()).all()
    }

    @Test func answerAndReasonAreKeptWithWhatTheyAreFor() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace, logs = try item("logs", model), events = try item("events", model)
            #expect(try await workspace.answer([logs], "Only a log", setsAside: false, former: nil).conflicts.isEmpty)
            #expect(try await workspace.answer([events], "Copied each night", setsAside: true, former: nil).conflicts.isEmpty)
            await read(workspace)
            #expect(model.report?.items.map(\.state) == [.setAside, .answered])
            #expect(model.report?.items.map { $0.answer?.isChanged } == [false, false])
            #expect(model.report?.items.map { $0.answer?.entry.author } == ["An", "An"])
            await #expect(throws: AnnotationScreenText.NotKept.empty) {
                _ = try await workspace.answer([logs], "  ", setsAside: true, former: "Only a log")
            }
            #expect(try await stored(workspace).count == 2)
        }
    }

    @Test func answerOfAnotherWindowIsNotOverwritten() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace, logs = try item("logs", model), editor = model.answers
            model.write(about: [logs], setsAside: true)
            editor.text = "Nobody needs one"
            #expect(try await workspace.answer([logs], "The row number", setsAside: false, former: nil).conflicts.isEmpty)

            editor.save()
            await editor.saving?.value
            #expect(editor.conflict?.mine?.value == "The row number" && editor.text == "Nobody needs one")
            #expect(try await stored(workspace).map(\.value) == ["The row number"])
            // Whoever sees both decides.
            editor.replaceOther()
            await editor.saving?.value
            let now = try await stored(workspace)
            #expect(now.map(\.value) == ["Nobody needs one"] && now.map(\.state) == [.dismissed])
            #expect(editor.conflict == nil)

            // One reason for both leaves the one that has a text by now.
            model.write(about: [logs, try item("events", model)], setsAside: true)
            editor.text = "Test data"
            editor.save()
            await editor.saving?.value
            #expect(editor.note == AnnotationScreenText.changedMeanwhile(1))
            #expect(Set(try await stored(workspace).map(\.value)) == ["Nobody needs one", "Test data"])
        }
    }

    /// The words alone do not say that another window meant the other of the
    /// two.
    @Test func anAnswerOfAnotherKindIsNotOverwritten() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace
            try await workspace.answer([try item("logs", model)], "Only a log", setsAside: false, former: nil)
            await read(workspace)
            let seen = try item("logs", model), editor = model.answers
            model.write(about: [seen], setsAside: false)
            editor.text = "An archive"
            try await workspace.answer([seen], "Only a log", setsAside: true, former: "Only a log")
            editor.save()
            await editor.saving?.value
            #expect(editor.conflict?.mine?.state == .dismissed)
            #expect(try await stored(workspace).map(\.value) == ["Only a log"])
        }
    }

    @Test func undoLeavesWhatAnotherWindowChanged() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace, logs = try item("logs", model), events = try item("events", model), editor = model.answers
            model.write(about: [logs, events], setsAside: true)
            editor.text = "Test data"
            editor.save()
            await editor.saving?.value
            #expect(try await stored(workspace).count == 2 && editor.done?.count == 2)
            try await workspace.answer([logs], "Only a log", setsAside: false, former: "Test data")
            editor.undo()
            await editor.saving?.value
            #expect(try await stored(workspace).map(\.value) == ["Only a log"])
            #expect(editor.note?.hasSuffix(": 1") == true && editor.done == nil)
        }
    }

    @Test func reopeningAnOldDismissalLeavesNoRow() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace, store = try #require(workspace.store), profile = try #require(workspace.activeProfileID)
            let former = try #require(try item("logs", model).finding.formerIDs.last)
            for id in [former, "index.unused.other"] {
                try store.recordRecommendationFeedback(
                    RecommendationFeedbackRecord(profileID: profile, insightID: id, action: .dismissed, ts: FoundThings.day)
                )
            }
            await read(workspace)
            let old = try item("logs", model)
            #expect(old.state == .setAside && old.dismissedBefore == FoundThings.day)
            // With a reason beside it, both have to go.
            #expect(try await workspace.answer([old], "Only a log", setsAside: true, former: nil).conflicts.isEmpty)
            await read(workspace)
            let key = workspace.findingsKey
            #expect(try await workspace.reopen(try item("logs", model)).isEmpty)
            #expect(workspace.findingsKey != key)
            #expect(try store.dismissedInsightIDs(profileID: profile) == ["index.unused.other"])
            #expect(try await stored(workspace).isEmpty)
            await read(workspace)
            #expect(try item("logs", model).state == .open)
        }
    }

    @Test func aTextThatChangedMeanwhileIsNotReopened() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace
            _ = try await workspace.answer([try item("logs", model)], "Only a log", setsAside: true, former: nil)
            await read(workspace)
            let seen = try item("logs", model)
            _ = try await workspace.answer([seen], "An archive", setsAside: true, former: "Only a log")
            #expect(try await workspace.reopen(seen).count == 1)
            #expect(try await stored(workspace).map(\.value) == ["An archive"])
        }
    }

    /// A reason stays a reason.
    @Test func anAnswerIsKeptForWhatIsThereNow() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace
            _ = try await workspace.answer([try item("logs", model)], "Only a log", setsAside: true, former: nil)
            try await exec("CREATE UNIQUE INDEX logs_msg ON logs (msg)", in: workspace)
            await workspace.refreshSchemaAndWait()
            await read(workspace)
            let changed = try item("logs", model)
            #expect(changed.answer?.isChanged == true && changed.state == .setAside)
            model.answers.keep(changed)
            await model.answers.saving?.value
            await read(workspace)
            let now = try item("logs", model)
            #expect(now.answer?.isChanged == false && now.state == .setAside && now.answer?.entry.value == "Only a log")
        }
    }

    /// A second window on the connection, which was edited meanwhile to lead to
    /// another file with the same tables.
    private func secondWindow(_ fixture: UnsavedWorkFixture) async throws -> WorkspaceViewModel {
        let window = try await fixture.windowOnEditedConnection("CREATE TABLE logs (msg TEXT NOT NULL); CREATE TABLE events (msg TEXT)")
        await window.refreshSchemaAndWait()
        await window.statisticsRefresh?.value
        await read(window)
        return window
    }

    @Test func eachWindowAnswersForWhereItLeads() async throws {
        try await withLogs { fixture, model in
            let first = fixture.workspace, second = try await secondWindow(fixture)
            defer { second.disconnect() }
            let other = second.findingsModel
            // Both are saved after the connection was edited.
            _ = try await first.answer([try item("logs", model)], "Test data only", setsAside: true, former: nil)
            _ = try await second.answer([try item("events", other)], "Copied each night", setsAside: true, former: nil)
            await read(first)
            await read(second)
            for (shown, own, foreign) in [(model, "logs", "events"), (other, "events", "logs")] {
                let mine = try item(own, shown), theirs = try item(foreign, shown)
                #expect(mine.state == .setAside && mine.answer?.isFromElsewhere == false, "\(own)")
                #expect(theirs.state == .open && theirs.answer?.isFromElsewhere == true, "\(foreign)")
            }
        }
    }

    @Test func anAnswerFromElsewhereIsKeptWithOneClick() async throws {
        try await withLogs { fixture, model in
            let first = fixture.workspace
            _ = try await first.answer([try item("logs", model)], "Test data only", setsAside: true, former: nil)
            let second = try await secondWindow(fixture)
            defer { second.disconnect() }
            let other = second.findingsModel, editor = other.answers
            let there = try item("logs", other)
            #expect(there.state == .open && there.answer?.entry.value == "Test data only")
            #expect(FindingsText.change(there.answer, of: there.finding) == "Written while this connection led to another server, database or file")
            #expect(FindingsText.keep(there) == "Set Aside Again")
            // The field takes the same words, too.
            #expect(FindingAnswerEditor.Draft([there], setsAside: true).canSave)

            editor.keep(there)
            await editor.saving?.value
            await read(second)
            let kept = try item("logs", other)
            #expect(kept.state == .setAside && kept.answer?.entry.value == "Test data only" && kept.answer?.isFromElsewhere == false)
            editor.undo()
            await editor.saving?.value
            await read(second)
            #expect(try item("logs", other).answer?.isFromElsewhere == true)
            // The text is again one of the first window.
            await read(first)
            #expect(try item("logs", model).state == .setAside)
        }
    }

    /// A suggestion of a rule or the assistant has to be read and saved.
    @Test func aSuggestionIsNotKeptWithOneClick() async throws {
        let item = try Self.suggested(FoundThings.withoutKey("logs")), kept = Kept(), model = await kept.model(FoundThings.report([item]))
        model.answers.keep(item)
        await model.answers.saving?.value
        #expect(kept.drafts.isEmpty)
    }

    /// A circle has its answer at any of its tables.
    @Test func anAnswerIsChangedWhereItStands() async throws {
        try await withLogs { fixture, _ in
            let workspace = fixture.workspace, circle = FoundThings.circle(["bills", "orders"])
            let place = SchemaAnnotation.Place(object: FoundThings.table("orders"))
            let entry = SchemaAnnotation(
                place: place, field: .finding(.referenceCycle), value: "Bills first", state: .confirmed, source: .person,
                changedAt: FoundThings.day
            )
            _ = try await workspace.changeAnnotations {
                try $0.confirm([.init(place: place, field: entry.field, value: entry.value, former: nil)], by: nil, seen: [:], at: Date())
            }
            let item = FindingsReport.Item(finding: circle, answer: FindingAnswer(entry: entry, status: .answered))
            #expect(try await workspace.answer([item], "Orders first", setsAside: false, former: "Bills first").conflicts.isEmpty)
            let now = try await stored(workspace)
            #expect(now.map(\.place) == [place] && now.map(\.value) == ["Orders first"])
        }
    }

    /// Of two equal indexes either can be the one that is found.
    @Test func anAnswerGoesToTheFindingThatTookThePlace() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace, editor = model.answers
            for name in ["msg_1", "msg_2"] { try await exec("CREATE INDEX \(name) ON logs (msg)", in: workspace) }
            await workspace.refreshSchemaAndWait()
            await read(workspace)
            @MainActor func repeated() throws -> FindingsReport.Item {
                try #require(model.report?.items.first { $0.finding.check == .indexRepeated })
            }
            let before = try repeated(), name = try #require(before.finding.place.column)
            _ = try await workspace.answer([before], "The report names it", setsAside: true, former: nil)
            try await exec("DROP INDEX \(name)", in: workspace)
            try await exec("CREATE INDEX msg_3 ON logs (msg)", in: workspace)
            await workspace.refreshSchemaAndWait()
            await read(workspace)

            let after = try repeated(), lost = try #require(model.lost.first)
            #expect(after.answer == nil && after.finding.id != before.finding.id)
            #expect(lost.candidate?.id == after.id && model.offers[after.id] == lost.entry)
            editor.move(lost.entry, to: after.finding)
            await editor.saving?.value
            await read(workspace)
            let now = try repeated()
            #expect(now.state == .setAside && now.answer?.isChanged == false && model.lost.isEmpty)
        }
    }

    @Test func anAnswerWithoutItsFindingIsDeletedByHand() async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace
            _ = try await workspace.answer([try item("events", model)], "Only a log", setsAside: false, former: nil)
            try await exec("DROP TABLE events", in: workspace)
            try await exec("CREATE TABLE events (id INTEGER PRIMARY KEY)", in: workspace)
            await workspace.refreshSchemaAndWait()
            await read(workspace)
            let lost = try #require(model.lost.first)
            #expect(lost.candidate == nil && model.counts[.noLongerFound] == 1)
            model.answers.delete(lost.entry)
            await model.answers.saving?.value
            #expect(model.answers.note == nil)
            #expect(try await stored(workspace).isEmpty)
        }
    }

    // MARK: Relationships

    /// `withLogs` with a column that is likely to refer to `customers`.
    private func withLikely(
        _ body: @MainActor (WorkspaceViewModel, FindingsModel, RelationshipSubject) async throws -> Void
    ) async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace
            try await exec("CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT)", in: workspace)
            try await exec("CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER)", in: workspace)
            await workspace.refreshSchemaAndWait()
            await read(workspace)
            let finding = try #require(likely(model)?.finding)
            try await body(workspace, model, try #require(RelationshipSubject(finding)))
        }
    }

    /// The one about `subject`, or the first.
    private func likely(_ model: FindingsModel, _ subject: RelationshipSubject? = nil) -> FindingsReport.Item? {
        model.report?.items.first {
            $0.finding.check == .likelyRelationship && (subject == nil || RelationshipSubject($0.finding) == subject)
        }
    }

    /// Decides as the buttons do, by what the screen shows.
    private func decide(_ decision: RelationshipDecisions.Decision, _ subject: RelationshipSubject, _ model: FindingsModel) async {
        model.answers.decide(RelationshipChoice(decision, subject, in: model.report?.relationships?.decisions))
        await model.answers.saving?.value
    }

    @Test func rejectingClosesTheFinding() async throws {
        try await withLikely { workspace, model, subject in
            await decide(.reject, subject, model)
            #expect(model.answers.done.map { FindingsText.done($0) } == L("Ruled out as a relationship."))
            let entry = try #require(try await stored(workspace).first)
            #expect(entry.field == .refersNotTo && entry.state == .dismissed && entry.author == "An")
            #expect(AnnotationScreenText.byline(entry).hasPrefix("Ruled out by An"))
            await read(workspace)
            #expect(likely(model) == nil && model.report?.decided == 1 && model.decided.isEmpty)
            #expect(model.report?.relationships?.standing.map(\.isConfirmed) == [false])
            model.filter = .answered
            #expect(model.decided.flatMap(\.standing).map(\.subject) == [subject] && model.counts[.answered] == 1)

            // Undone at once, or taken back later.
            model.answers.undo()
            await model.answers.saving?.value
            await read(workspace)
            #expect(try await stored(workspace).isEmpty && likely(model) != nil)
            await decide(.confirm, subject, model)
            await read(workspace)
            #expect(likely(model) == nil && model.report?.relationships?.standing.map(\.isConfirmed) == [true])
            #expect(model.forAssistant.confirmed == 1 && model.forAssistant.answered == 0)
            await decide(.takeBack, subject, model)
            await read(workspace)
            #expect(try await stored(workspace).isEmpty && likely(model) != nil)
        }
    }

    /// The person saw no decision there.
    @Test func aDecisionOfAnotherWindowIsNotReplaced() async throws {
        try await withLikely { workspace, model, subject in
            let seen = model.report?.relationships?.decisions, target = try workspace.answerTarget()
            _ = try await workspace.decide(RelationshipChoice(.reject, subject, in: seen), target)
            let late = try await workspace.decide(RelationshipChoice(.confirm, subject, in: seen), target)
            #expect(late.staying == 1 && late.steps.isEmpty)
            #expect(try await stored(workspace).map(\.field) == [.refersNotTo])
            await decide(.confirm, subject, model)
            #expect(model.answers.note == AnnotationScreenText.changedMeanwhile(1) && model.answers.done == nil)
        }
    }

    /// Also when every row has a match, from the button to the last number.
    @Test func aCheckNeverConfirms() async throws {
        try await withLikely { workspace, model, subject in
            let stand = ReadingStand(), reading = try await openCheck(stand, subject, model, in: workspace)
            reading.start()
            stand.give(ReadingStand.check(reading.reading, rows: 9, withoutParent: 0, .finished))
            await reading.settle()
            let check = try #require(workspace.relationshipRows.checks[subject])
            #expect(check.rows == 9 && check.withoutParent == 0 && check.evidence.count == .exact)
            await read(workspace)
            #expect(try await stored(workspace).isEmpty && likely(model)?.state == .open)
            // It is no decision either, and has none of its signs.
            #expect(check.evidence.mark != .confirmed && model.report?.decided == 0)
            #expect(model.report?.relationships?.decisions.standing(subject) == nil && model.forAssistant.confirmed == 0)
        }
    }

    // MARK: A check of the rows

    enum Leaving: CaseIterable { case row, heading, filter, search, report, tab }

    /// Opens the row of the likely relationship, and in it a check that the
    /// stand answers.
    private func openCheck(
        _ stand: ReadingStand, _ subject: RelationshipSubject, _ model: FindingsModel, in workspace: WorkspaceViewModel
    ) async throws -> ReadingModel {
        let rows = workspace.relationshipRows, finding = try #require(likely(model, subject)).id
        rows.newReading = { reading, _ in stand.model(of: reading.table, reading.measures) }
        model.setOpen(.finding(finding), true)
        let asked = try #require(await workspace.rows(of: .columns(subject)))
        rows.openCheck(.columns(subject), asked, in: .finding(finding))
        let reading = try #require(rows.open?.reading)
        reading.load()
        await reading.settle()
        return reading
    }

    @Test func aCheckIsHeldUntilItsRowCloses() async throws {
        try await withLikely { workspace, model, subject in
            let stand = ReadingStand(), rows = workspace.relationshipRows, place = RelationshipPlace.columns(subject)
            let reading = try await openCheck(stand, subject, model, in: workspace), finding = try #require(likely(model)).id
            #expect(rows.canRead() && stand.runs.isEmpty)
            #expect(model.openRow(of: place) == .finding(finding))
            // Asked for again, it is the same one.
            let again = try #require(await workspace.rows(of: place))
            rows.openCheck(place, again, in: .finding(finding))
            #expect(rows.open?.reading === reading)

            reading.start()
            stand.give(ReadingStand.check(reading.reading, rows: 40, withoutParent: 2))
            try await until { await reading.result != nil }
            #expect(rows.check(of: subject)?.withoutParent == 2 && rows.checks.isEmpty)
            // Another row, and the same findings read again.
            model.setOpen(.check(.noPrimaryKey), true)
            await read(workspace)
            #expect(rows.open?.reading === reading && stand.pauses == 0)

            stand.whenPaused = ReadingStand.check(reading.reading, rows: 50, withoutParent: 3, .early(.stopped))
            model.setOpen(.finding(finding), false)
            #expect(rows.open == nil)
            await reading.settle()
            #expect(stand.pauses == 1)
            // What it counted until then stays, and decides nothing.
            #expect(rows.checks[subject]?.withoutParent == 3 && rows.check(of: subject)?.withoutParent == 3)
            #expect(try await stored(workspace).isEmpty)
        }
    }

    /// Nobody could see or stop it any more.
    @Test(arguments: Leaving.allCases)
    func aCheckEndsWithItsRow(leaving: Leaving) async throws {
        try await withLikely { workspace, model, subject in
            let stand = ReadingStand(), finding = try #require(likely(model)).id
            workspace.openTool(.insights)
            if leaving == .heading { try await addAnotherLikely(model, in: workspace) }
            _ = try await openCheck(stand, subject, model, in: workspace)
            switch leaving {
            case .row: model.setOpen(.finding(finding), false)
            case .heading: model.setOpen(.check(.likelyRelationship), false)
            case .filter: model.filter = .answered
            case .search: model.search = "no table is called so"
            case .report: await model.load { _ in FoundThings.report([Finding]()) }
            case .tab: workspace.closeTab(id: WorkspaceTab.tool(.insights).id)
            }
            // Without this the wait below lasts until its limit.
            try #require(workspace.relationshipRows.open == nil)
            // Which it had for the size of the table.
            try await until { await stand.isConnectionClosed }
        }
    }

    /// A heading stands above several findings alone. Closing it closes the row
    /// of the check, whether or not that reads.
    @Test func aRunningCheckEndsWithItsHeading() async throws {
        try await withLikely { workspace, model, subject in
            try await addAnotherLikely(model, in: workspace)
            let stand = ReadingStand(), rows = workspace.relationshipRows, reading = try await openCheck(stand, subject, model, in: workspace)
            stand.whenPaused = ReadingStand.check(reading.reading, rows: 50, withoutParent: 3, .early(.stopped))
            reading.start()
            model.setOpen(.check(.likelyRelationship), false)
            try #require(rows.open == nil)
            await reading.settle()
            #expect(stand.pauses == 1 && rows.checks[subject]?.withoutParent == 3)
        }
    }

    /// With two of them the check has a heading.
    private func addAnotherLikely(_ model: FindingsModel, in workspace: WorkspaceViewModel) async throws {
        try await exec("CREATE TABLE bills (id INTEGER PRIMARY KEY, customer_id INTEGER)", in: workspace)
        await workspace.refreshSchemaAndWait()
        await read(workspace)
        try #require(model.heading(for: .likelyRelationship)?.count == 2)
    }

    /// Its numbers are the reason that a person waits for.
    @Test func aRunningCheckOutlastsASearchAndAFilter() async throws {
        try await withLikely { workspace, model, subject in
            let stand = ReadingStand(), rows = workspace.relationshipRows, place = RelationshipPlace.columns(subject)
            let reading = try await openCheck(stand, subject, model, in: workspace)
            reading.start()
            for (hide, show) in [
                ({ model.search = "no table is called so" }, { model.search = "" }), ({ model.filter = .answered }, { model.filter = .open }),
            ] {
                hide()
                #expect(model.openRow(of: place) == nil && rows.open?.reading === reading)
                show()
                #expect(model.openRow(of: place) != nil && rows.open?.reading === reading)
            }
            #expect(stand.pauses == 0)

            // One that ended while it was hidden still has its panel.
            model.search = "no table is called so"
            stand.give(ReadingStand.check(reading.reading, rows: 50, withoutParent: 3, .finished))
            await reading.settle()
            model.search = ""
            #expect(rows.open?.reading === reading && model.openRow(of: place) != nil)

            // Nothing brings the row of another list back.
            model.search = "no table is called so"
            await model.load { _ in FoundThings.report([Finding]()) }
            #expect(rows.open == nil && rows.checks[subject]?.withoutParent == 3)
        }
    }

    @Test func closingInsightsAsksAboutARunningCheck() async throws {
        try await withLikely { workspace, model, subject in
            let stand = ReadingStand(), asked = UnsavedWorkQuestionTests.Asked(), tab = WorkspaceTab.tool(.insights)
            workspace.askAboutUnsavedWork = asked.ask
            stand.list = { item, untilOver in workspace.runningWork.start(item) { _ in await untilOver() } }
            workspace.openTool(.insights)
            let reading = try await openCheck(stand, subject, model, in: workspace)
            stand.whenPaused = ReadingStand.check(reading.reading, rows: 50, withoutParent: 3, .early(.stopped))
            #expect(!workspace.hasUnsavedChanges(tab))
            reading.start()
            stand.give(ReadingStand.check(reading.reading, rows: 40, withoutParent: 2))
            try await until { await reading.result != nil }
            let items = [UnsavedWork.Item.runningReading(of: "orders", keepsNumbers: true)]
            // Named once by a step that ends the connection.
            for step in [UnsavedWork.Step.closingTabs, .closingWindow, .disconnecting] {
                #expect(workspace.unsavedWork(before: step).items == items, "\(step)")
            }

            workspace.confirmingClose(of: [tab])
            #expect(asked.works.map(\.items) == [items] && asked.works.first?.save == nil)
            #expect(workspace.relationshipRows.open?.reading === reading && stand.pauses == 0)
            asked.answer = .discard
            workspace.confirmingClose(of: [tab])
            try await until { await stand.pauses == 1 }
            await reading.settle()
            #expect(workspace.relationshipRows.open == nil && !workspace.tabs.contains { $0.id == tab.id })
            #expect(workspace.relationshipRows.checks[subject]?.withoutParent == 3)
        }
    }

    /// Its last result comes after the connection has gone, whose end can close
    /// the check first.
    @Test(arguments: [false, true])
    func anotherConnectionGetsNoCheckOfTheOneBefore(isClosedFirst: Bool) async throws {
        try await withLikely { workspace, model, subject in
            let stand = ReadingStand(), rows = workspace.relationshipRows
            let reading = try await openCheck(stand, subject, model, in: workspace)
            reading.start()
            stand.give(ReadingStand.check(reading.reading, rows: 40, withoutParent: 2))
            try await until { await reading.result != nil }
            if isClosedFirst { rows.close() }
            rows.reset()
            stand.give(ReadingStand.check(reading.reading, rows: 50, withoutParent: 3, .early(.stopped)))
            await reading.settle()
            #expect(rows.open == nil && rows.checks.isEmpty)
        }
    }

    // MARK: Closing

    @Test(arguments: [UnsavedWork.Answer.save, .discard, .cancel])
    func textBeingTypedIsAskedAboutOnClose(answer: UnsavedWork.Answer) async throws {
        try await withLogs { fixture, model in
            let workspace = fixture.workspace, asked = UnsavedWorkQuestionTests.Asked(), logs = try item("logs", model)
            workspace.askAboutUnsavedWork = asked.ask
            asked.answer = answer
            workspace.openTool(.insights)
            let tab = WorkspaceTab.tool(.insights)
            #expect(workspace.tabs.contains { $0.id == tab.id } && !workspace.hasUnsavedChanges(tab))
            model.write(about: [logs], setsAside: true)
            model.answers.text = "Only a log"
            let label = try #require(model.answers.unsaved)
            #expect(label == L("Reason to set aside: \(FindingWords.title(logs.finding))"))

            workspace.confirmingClose(of: [tab])
            #expect(asked.works.map(\.items) == [[.annotation(label)]] && asked.works.first?.save != nil)
            await model.answers.saving?.value
            let deadline = ContinuousClock.now + .seconds(60)
            while answer != .cancel, workspace.tabs.contains(where: { $0.id == tab.id }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(workspace.tabs.contains { $0.id == tab.id } == (answer == .cancel))
            #expect(try await stored(workspace).map(\.value) == (answer == .save ? ["Only a log"] : []))
            #expect((model.answers.unsaved != nil) == (answer == .cancel))
        }
    }

    // MARK: Lists of names

    /// Its raw value is for the store and for files.
    @Test func anAnswerIsCalledByItsCheck() {
        #expect(AnnotationScreenText.field(.finding(.noPrimaryKey)) == FindingWords.name(.noPrimaryKey))
        let answer = FoundThings.answered(FoundThings.withoutKey("logs"), "A log", setAside: true).answer
        #expect(answer.map { AnnotationScreenText.byline($0.entry).hasPrefix("Set aside by Ann") } == true)
    }

    @Test func aTextOfALaterVersionIsNotCalledByItsRawValue() {
        #expect(AnnotationScreenText.field(SchemaAnnotation.Field(rawValue: "colour")) == L("Text of a newer version"))
    }
}
