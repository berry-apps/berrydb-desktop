import AppKit
import BerryCore
import BerryDriverKit
import Foundation
import Observation

/// What `ReviewChangesSheet` shows and does: the statements a grid or a
/// designer is about to run, what `ProtectionGate` asks before they may, and
/// the run itself. The sheet puts the gate's question itself, so that one
/// screen holds the statements and their confirmation; the gate still decides
/// what is asked and whether the answer is enough.
@MainActor
@Observable
final class ReviewChangesSheetModel: Identifiable {
    /// Runs the statements with the approval given in the sheet. Returns why
    /// nothing was saved, or nil. The owner closes the sheet when it is done
    /// with it; until then the statements can be committed again.
    typealias Run = @MainActor (WriteAuthorization) async -> String?

    /// What the sheet shows and runs.
    struct Content {
        var statements: [PlannedStatement]
        var notes: [Int: String] = [:]
        var details: SchemaReviewDetails?
        var run: Run
    }

    /// The option to write the statements so that others can go on using the
    /// tables.
    struct OnlineChoice {
        let change: OnlineSchemaChange
        /// How the sheet opens.
        let isOn: Bool
        let content: @MainActor (Bool) -> Content
    }

    let title: String
    /// Exactly what runs, in this order.
    private(set) var statements: [PlannedStatement]
    /// What a statement does not say plainly, by its position.
    private(set) var notes: [Int: String]
    /// How many rows are changed, added and deleted; nil for a schema change.
    let summary: String?
    /// What happens around the statements that they do not show.
    let explanation: String?
    /// What Cancel leaves behind.
    let cancelHint: String
    /// What the statements cost beyond what they say.
    private(set) var warnings: [String]
    /// What a schema change costs and touches, where that is looked up.
    private(set) var details: SchemaReviewDetails?
    /// Nil where the statements have no such form.
    let onlineChoice: OnlineChoice?
    private(set) var isOnline = false
    /// The rows of an undone save that stay as they are.
    let leftOut: [RowLeftOut]
    let session: Session
    let target: WriteTarget
    /// What a file with the statements is called at first. Nil where they
    /// make no sense outside the app.
    let fileName: String?
    /// What to do after a part was applied, once that is so. Nil for the words
    /// of a designer.
    private(set) var partialNote: String?

    /// What the gate asks for these statements.
    private(set) var level: DangerLevel
    /// The name typed to confirm, when the gate asks for one.
    var typedName = ""
    private(set) var isCommitting = false
    /// Why the last Commit saved nothing, or not all.
    private(set) var error: String?
    /// Some of the statements stay applied after the last Commit, so the same
    /// ones cannot run again.
    private(set) var isPartlyApplied = false
    /// Stop was pressed, and what ran is being undone.
    private(set) var isStopping = false

    @ObservationIgnored private let step: @MainActor () -> Int?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private let savedSoFar: @MainActor () -> ApplyProgress?
    @ObservationIgnored private let keepsPart: @MainActor () -> Bool
    @ObservationIgnored private let noteOnPart: @MainActor () -> String?
    @ObservationIgnored private var run: Run
    /// What was made for either position of the option, so that switching back
    /// asks the server nothing again.
    @ObservationIgnored private var contents: [Bool: Content] = [:]

    init(
        title: String = L("Review Changes"), statements: [PlannedStatement], notes: [Int: String] = [:],
        summary: String? = nil, explanation: String? = nil, cancelHint: String = L("Runs nothing and keeps the changes."),
        notices: [String] = [], leftOut: [RowLeftOut] = [],
        changesSchema: Bool = false, details: SchemaReviewDetails? = nil, session: Session, fileName: String? = nil,
        partialNote: @escaping @MainActor () -> String? = { nil },
        progress: @escaping @MainActor () -> ApplyProgress? = { nil },
        keepsPart: @escaping @MainActor () -> Bool = { false }, step: @escaping @MainActor () -> Int? = { nil },
        run: @escaping Run
    ) {
        self.title = title
        self.leftOut = leftOut
        self.statements = statements
        self.notes = notes
        self.summary = summary
        self.explanation = explanation
        self.details = details
        onlineChoice = nil
        self.cancelHint = cancelHint
        self.session = session
        self.fileName = fileName
        target = WriteTarget(session: session, running: statements.map(\.sql))
        level = QueryService.level(of: statements.map(\.sql), on: session)
        savedSoFar = progress
        self.keepsPart = keepsPart
        noteOnPart = partialNote
        self.step = step
        self.run = run
        warnings = notices + Self.warnings(for: statements, changesSchema: changesSchema, on: session)
    }

    /// A schema change that can be written for tables in use.
    init(
        choice: OnlineChoice, session: Session, fileName: String? = nil, partialNote: @escaping @MainActor () -> String? = { nil },
        keepsPart: @escaping @MainActor () -> Bool = { false }, step: @escaping @MainActor () -> Int? = { nil }
    ) {
        title = L("Review Changes")
        cancelHint = L("Runs nothing and keeps the changes.")
        leftOut = []
        let content = choice.content(choice.isOn)
        statements = content.statements
        notes = content.notes
        details = content.details
        run = content.run
        contents = [choice.isOn: content]
        onlineChoice = choice
        isOnline = choice.isOn
        summary = nil
        explanation = nil
        self.session = session
        self.fileName = fileName
        target = WriteTarget(session: session, running: content.statements.map(\.sql))
        level = QueryService.level(of: content.statements.map(\.sql), on: session)
        savedSoFar = { nil }
        self.keepsPart = keepsPart
        noteOnPart = partialNote
        self.step = step
        warnings = Self.warnings(for: content.statements, changesSchema: true, on: session)
    }

    /// Shows the statements in the other form. What was typed to confirm the
    /// ones before does not count for these.
    func setOnline(_ isOn: Bool) {
        guard let onlineChoice, isOn != isOnline, !isCommitting, !isPartlyApplied else { return }
        details?.stop()
        let content = contents[isOn] ?? onlineChoice.content(isOn)
        contents[isOn] = content
        isOnline = isOn
        statements = content.statements
        notes = content.notes
        details = content.details
        run = content.run
        level = QueryService.level(of: content.statements.map(\.sql), on: session)
        warnings = Self.warnings(for: content.statements, changesSchema: true, on: session)
        typedName = ""
        error = nil
    }

    private static func warnings(for statements: [PlannedStatement], changesSchema: Bool, on session: Session) -> [String] {
        var warnings = alterationWarnings(for: statements, driver: session.config.driver)
        let standsAlone = statements.contains { $0.online?.standsAlone == true }
        if standsAlone { warnings.append(SchemaReviewText.severalSteps()) }
        if SessionStateTracker.shared.state(for: session.id).hasOpenTransaction {
            let transactions = session.dialect.transactions
            // The banner's words for a transaction that stays open would read
            // as if this sheet's own Commit ended it.
            if standsAlone {
                warnings.append(writeFailureMessage(OpenTransactionRefusal.standsAlone))
            } else if changesSchema && transactions.ddl == .implicitCommit {
                warnings.append(openTransactionNote(transactions, changesSchema: true))
            } else {
                warnings.append(L("A transaction is open. The statements run inside it and become permanent only when that transaction is committed."))
            }
        }
        if let note = BufferStatusBar.oneByOneNote(
            pendingCount: statements.count, savesOneByOne: !session.supportsTransactions && !changesSchema
        ) {
            warnings.append(note.explanation)
        }
        return warnings
    }

    /// The question of the gate, in the words its own dialog uses.
    var question: String? { level.question }

    /// What has to be typed, when a click is not enough.
    var expectedName: String? { level.expectedName }

    /// How far a save without a transaction got.
    var progress: ApplyProgress? { isCommitting ? savedSoFar() : nil }

    /// Which statement runs now, where the run says so.
    var stepText: String? {
        guard isCommitting, let position = step() else { return nil }
        return SchemaReviewText.step(position, of: statements)
    }

    /// Copying a large table takes long enough to change one's mind, and up
    /// to its end nothing is permanent. An index that others write past waits
    /// for their transactions without a limit, and a new constraint is checked
    /// against every row.
    var canStop: Bool {
        isCommitting && (SchemaReviewText.copiesTable(statements) || SchemaReviewText.runsBesideWrites(statements))
    }

    func stop() {
        guard canStop, !isStopping else { return }
        isStopping = true
        work?.cancel()
    }

    var canCommit: Bool {
        guard !isCommitting, !isPartlyApplied, !statements.isEmpty else { return false }
        guard let expectedName else { return true }
        return typedName == expectedName
    }

    /// The statements as a script.
    var script: String {
        statements.map { $0.sql.hasSuffix(";") ? $0.sql : $0.sql + ";" }.joined(separator: "\n")
    }

    /// Why the last attempt to write a file failed.
    private(set) var fileError: String?

    /// Writes the statements to a file, and runs nothing.
    func save(chooseFile: @MainActor (String) -> URL? = { ExportPanel.chooseFile(named: $0, fileExtension: "sql") }) {
        guard let fileName, let url = chooseFile(fileName) else { return }
        do {
            try Data((script + "\n").utf8).write(to: url, options: .atomic)
            fileError = nil
            NSAccessibility.announce(L("SQL file saved."))
        } catch {
            fileError = error.localizedDescription
        }
    }

    /// Asks the gate and runs the statements it approved. `isCommitting` is
    /// set before this returns, so that a second press does nothing.
    @discardableResult
    func commit() -> Task<Void, Never>? {
        guard canCommit else { return nil }
        isCommitting = true
        error = nil
        let task = Task {
            let shown = level
            // It reads the tables that the statements are about to lock.
            let wasCut = await details?.endReading() == true
            if let authorization = await authorize() {
                error = await run(authorization)
                partialNote = noteOnPart()
                isPartlyApplied = keepsPart()
                authorization.finish()
            } else {
                // With the same question, macOS did not confirm the owner.
                error = level == shown
                    ? L("Not confirmed. Nothing was changed.") : L("Not approved. Check what is asked and commit again.")
            }
            isCommitting = false
            isStopping = false
            // The sheet stays open with the same statements.
            if wasCut, error != nil, !isPartlyApplied { Task { [details] in await details?.load() } }
        }
        work = task
        return task
    }

    private func authorize() async -> WriteAuthorization? {
        let sql = statements.map(\.sql)
        let authorization = await QueryService.authorize(
            sql, on: session, presenter: ReviewAnswer(level: level, typedName: typedName)
        )
        // The gate asks for more than was shown, for example because the
        // warning before deletions was switched on meanwhile.
        if authorization == nil { level = QueryService.level(of: sql, on: session) }
        return authorization
    }
}

extension DangerLevel {
    /// The question of the gate, in the words its own dialog uses.
    var question: String? {
        switch self {
        case .safe: nil
        case .confirm(let reason), .typedConfirm(_, let reason): AlertWritePrompter.message(for: reason)
        }
    }

    var expectedName: String? {
        if case .typedConfirm(let name, _) = self { return name }
        return nil
    }
}

/// What Commit answers the gate: yes to the question the sheet showed, and to
/// no other.
struct ReviewAnswer: WritePrompter {
    let level: DangerLevel
    let typedName: String

    func present(_ prompt: WritePrompt) async -> WritePromptAnswer {
        prompt.level == level ? .approved(typed: typedName) : .declined
    }
}
