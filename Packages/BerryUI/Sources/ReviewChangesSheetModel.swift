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

    let title: String
    /// Exactly what runs, in this order.
    let statements: [PlannedStatement]
    /// What a statement does not say plainly, by its position.
    let notes: [Int: String]
    /// How many rows are changed, added and deleted; nil for a schema change.
    let summary: String?
    /// What happens around the statements that they do not show.
    let explanation: String?
    /// What Cancel leaves behind.
    let cancelHint: String
    /// What the statements cost beyond what they say.
    let warnings: [String]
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

    @ObservationIgnored private let savedSoFar: @MainActor () -> ApplyProgress?
    @ObservationIgnored private let keepsPart: @MainActor () -> Bool
    @ObservationIgnored private let noteOnPart: @MainActor () -> String?
    @ObservationIgnored private let run: Run

    init(
        title: String = L("Review Changes"), statements: [PlannedStatement], notes: [Int: String] = [:],
        summary: String? = nil, explanation: String? = nil, cancelHint: String = L("Runs nothing and keeps the changes."),
        notices: [String] = [], leftOut: [RowLeftOut] = [],
        changesSchema: Bool = false, session: Session, fileName: String? = nil,
        partialNote: @escaping @MainActor () -> String? = { nil },
        progress: @escaping @MainActor () -> ApplyProgress? = { nil },
        keepsPart: @escaping @MainActor () -> Bool = { false }, run: @escaping Run
    ) {
        self.title = title
        self.leftOut = leftOut
        self.statements = statements
        self.notes = notes
        self.summary = summary
        self.explanation = explanation
        self.cancelHint = cancelHint
        self.session = session
        self.fileName = fileName
        target = WriteTarget(session: session)
        level = QueryService.level(of: statements.map(\.sql), on: session)
        savedSoFar = progress
        self.keepsPart = keepsPart
        noteOnPart = partialNote
        self.run = run

        var warnings = notices + alterationWarnings(for: statements, driver: session.config.driver)
        if SessionStateTracker.shared.state(for: session.id).hasOpenTransaction {
            let transactions = session.dialect.transactions
            // The banner's words for a transaction that stays open would read
            // as if this sheet's own Commit ended it.
            warnings.append(changesSchema && transactions.ddl == .implicitCommit
                ? openTransactionNote(transactions, changesSchema: true)
                : L("A transaction is open. The statements run inside it and become permanent only when that transaction is committed."))
        }
        if let note = BufferStatusBar.oneByOneNote(
            pendingCount: statements.count, savesOneByOne: !session.supportsTransactions && !changesSchema
        ) {
            warnings.append(note.explanation)
        }
        self.warnings = warnings
    }

    /// The question of the gate, in the words its own dialog uses.
    var question: String? { level.question }

    /// What has to be typed, when a click is not enough.
    var expectedName: String? { level.expectedName }

    /// How far a save without a transaction got.
    var progress: ApplyProgress? { isCommitting ? savedSoFar() : nil }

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
        return Task {
            if let authorization = await authorize() {
                error = await run(authorization)
                partialNote = noteOnPart()
                isPartlyApplied = keepsPart()
                authorization.finish()
            } else {
                error = L("Not approved. Check what is asked and commit again.")
            }
            isCommitting = false
        }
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
