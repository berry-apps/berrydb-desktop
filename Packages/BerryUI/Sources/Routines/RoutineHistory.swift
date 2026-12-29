import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import SwiftUI

/// How the schema history reads functions, procedures and triggers. All of it
/// comes from the store, so it never waits for a reading of the server.
struct RoutineHistory {
    /// Of one routine: the changes that touched it, newest first, with the
    /// counts of what they did to it.
    typealias ReadMarks = @MainActor (_ of: RoutineID) async throws -> [SchemaChangeRecord]
    typealias ReadRows = @MainActor (_ changeID: Int64, _ only: RoutineID?) async throws -> [RoutineChangeRow]
    typealias ReadText = @MainActor (_ row: RoutineChangeRow) async throws -> RoutineTextChange
    typealias ReadRecorded = @MainActor () async throws -> [RoutineID]
    /// Why a change of its text alone is not recorded.
    typealias ReadGap = @MainActor (_ of: RoutineID) async throws -> RoutineGap?

    /// What decides which changes the history can hold.
    struct Setting: Equatable {
        /// Nil while no saved connection is open.
        var driver: DriverID?
        var keepsTexts = true
    }

    var marks: ReadMarks = { _ in [] }
    var rows: ReadRows = { _, _ in [] }
    var text: ReadText = { _ in .earlierGone }
    var recorded: ReadRecorded = { [] }
    var gap: ReadGap = { _ in nil }
    var setting = Setting()

    /// Those of `recorded` that a list without the tables of the triggers can
    /// mean by `object`. The ones that are `stored` now, where there are any:
    /// the history also has those that were removed.
    static func routines(of object: SchemaObject, in recorded: [RoutineID], stored: Set<RoutineID>) -> [RoutineID] {
        let named = recorded.filter { $0.isListed(as: object) }, left = named.filter { stored.contains($0) }
        return left.isEmpty ? named : left
    }
}

/// What can be said about the text of a routine that changed. Texts are masked
/// before they are stored, so that is what is compared.
enum RoutineTextChange: Equatable, Sendable {
    case compared(TextComparison, isSpacingAlone: Bool)
    /// `isMasked` tells that a value in the text is masked.
    case same(isMasked: Bool)
    /// Of the version before this one nothing is kept.
    case earlierGone
    /// One of the two is not there. With nil when nobody knows why.
    case missing(RoutineGap?)
    /// The start of the last text, of a routine that is gone. It stands in
    /// `before`, and `after` is empty.
    case last(TextComparison)

    /// Compares the texts, by the ids of their versions. Not for the main
    /// actor: a text can have a million characters.
    init(_ row: RoutineChangeRow, texts: [Int64: String]) throws {
        if row.isGone {
            if let before = row.before, let text = texts[before.id] {
                self = .last(TextComparison.start(of: text))
            } else {
                self = .missing(row.before?.gap)
            }
            return
        }
        guard let before = row.before, let after = row.after else {
            self = .earlierGone
            return
        }
        guard let old = texts[before.id], let new = texts[after.id] else {
            self = .missing(texts[after.id] == nil ? after.gap : before.gap)
            return
        }
        if old == new {
            self = .same(isMasked: new.contains(SQLSecretRedactor.mask))
        } else {
            try Task.checkCancellation()
            let isSpacingAlone = old.lazy.filter { !$0.isWhitespace }.elementsEqual(new.lazy.filter { !$0.isWhitespace })
            self = .compared(try TextComparison.ofLines(old, new), isSpacingAlone: isSpacingAlone)
        }
    }
}

/// The mask finds what looks like a password, and others can remain.
extension RoutineTextChange: CustomStringConvertible, CustomReflectable {
    var description: String {
        switch self {
        case .compared: "compared"
        case .same: "same"
        case .earlierGone: "earlierGone"
        case .missing: "missing"
        case .last: "last"
        }
    }
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// The words of the schema history about functions, procedures and triggers.
/// Why something is missing is in `RoutineWords`.
enum RoutineHistoryText {
    static func symbol(_ kind: RoutineChange.Kind) -> String {
        switch kind {
        case .added: SchemaChangeText.symbol(.added)
        case .changed: SchemaChangeText.symbol(.changed)
        case .removed: SchemaChangeText.symbol(.removed)
        case .nowListed: "eye"
        case .noLongerListed: "eye.slash"
        }
    }

    /// Nil where the list does not tell what happened on the server.
    static func change(_ kind: RoutineChange.Kind) -> SchemaChangeKind? {
        switch kind {
        case .added: .added
        case .changed: .changed
        case .removed: .removed
        case .nowListed, .noLongerListed: nil
        }
    }

    /// Two tables can each have a trigger of one name.
    static func name(_ id: RoutineID) -> String { RoutinesText.name(of: id) + (id.table.map { " (\($0.name))" } ?? "") }

    static func caption(of row: RoutineChangeRow) -> String { RoutineWording.kind(row.routine) + " · " + RoutineWords.change(row.kind) }

    static func turned(_ turned: RoutineChangeRow.Switch) -> String {
        switch turned {
        case .turnedOff: L("The trigger was turned off.")
        case .turnedOn: L("The trigger was turned on.")
        case .isOff: L("The trigger is turned off.")
        }
    }

    /// What is said about the text beside a comparison, or in place of one.
    /// Where only facts differ, the text did not change and nothing is said.
    static func notes(on text: RoutineTextChange, of row: RoutineChangeRow) -> [String] {
        let hasFacts = !row.attributes.isEmpty || row.turned != nil
        let cut = L("Only the first part of the text is shown.")
        switch text {
        case .last(let last): return last.isCut ? [cut] : []
        case .missing(let gap) where row.isGone: return [L("No text of it is kept.") + (gap.map { " " + RoutineWords.reason($0) } ?? "")]
        case let .compared(comparison, isSpacingAlone):
            var notes: [String] = []
            if isSpacingAlone { notes.append(L("Only spaces and line breaks differ.")) }
            if comparison.isCoarse { notes.append(L("The texts differ too much to compare every line, so equal lines can be marked too.")) }
            if comparison.isCut { notes.append(cut) }
            return notes
        case .same where hasFacts: return []
        case .same where [row.before?.gap, row.after?.gap].contains(RoutineGap.unknown):
            // Its facts were not compared, so they can be what changed.
            return [L("The kept text is the same."), RoutineWords.reason(.unknown)]
        case .same(let isMasked): return [L("The kept text is the same.")] + (isMasked ? [L("A masked value can be what changed.")] : [])
        case .earlierGone: return [SchemaChangeText.caption(of: SchemaChangeRow(kind: .changed, subject: .earlierDefinitionGone))]
        case .missing(let gap): return [L("The texts cannot be compared.") + (gap.map { " " + RoutineWords.reason($0) } ?? "")]
        }
    }

    /// Above all of them: when they were read, where that was later than the
    /// time of the change, what a list from which some can be missing means,
    /// and what was done to the texts.
    static func notes(
        on rows: [RoutineChangeRow], gaps: [RoutineGap], at date: Date? = nil, _ setting: RoutineHistory.Setting = .init()
    ) -> [String] {
        var notes: [String] = []
        if let date, let foundAt = rows.lazy.compactMap(\.foundAt).max(), foundAt.timeIntervalSince(date) >= 60 {
            notes.append(L("Functions, procedures and triggers were read on \(ReadTime.withDay(foundAt))."))
        }
        if rows.contains(where: { $0.kind == .nowListed || $0.kind == .noLongerListed }) {
            var seen = Set<String>()
            notes += gaps.map { RoutineWords.listReason($0) }.filter { seen.insert($0).inserted }
        }
        if setting.driver == .sqlserver, rows.contains(where: { $0.kind == .added || $0.kind == .removed }) { notes.append(onlyWhatIsSeen) }
        if rows.contains(where: { $0.kind == .changed }) {
            notes.append(setting.keepsTexts ? RoutineWords.maskedText() + " " + maskAlone : textsOff)
        } else if setting.keepsTexts, rows.contains(where: \.isGone) {
            notes.append(RoutineWords.maskedText())
        }
        return notes
    }

    /// What the history of one routine does not tell.
    static func limits(_ setting: RoutineHistory.Setting, gap: RoutineGap?) -> String {
        let text = !setting.keepsTexts ? textsOff : gap.map { RoutineWords.reason($0) + " " + textAlone } ?? maskAlone
        return setting.driver == .sqlserver ? text + " " + onlyWhatIsSeen : text
    }

    private static var textsOff: String {
        L("This connection does not keep the text of functions, procedures and triggers.") + " " + textAlone
    }

    private static var textAlone: String { L("A change of the text alone is not recorded.") }

    /// It says of no single object that the account may not see it, so one
    /// that is gone from the list can still be there.
    private static var onlyWhatIsSeen: String { L("SQL Server lists only what the account may see.") }

    /// The masked text of both versions is the same then.
    static var maskAlone: String { L("If only a masked value changed, no change is recorded.") }

    /// What `mark`, which counts one routine alone, did to it.
    static func summary(of mark: SchemaChangeRecord) -> String {
        let isListWhole = RoutineReader.listGaps(of: mark).isEmpty
        var kinds: [RoutineChange.Kind] = []
        if mark.routinesAdded > 0 { kinds.append(isListWhole ? .added : .nowListed) }
        if mark.routinesChanged > 0 { kinds.append(.changed) }
        if mark.routinesRemoved > 0 { kinds.append(isListWhole ? .removed : .noLongerListed) }
        return kinds.map { RoutineWords.change($0) }.joined(separator: " · ")
    }

    static func recorded(from date: Date) -> String {
        L("Changes to functions, procedures and triggers are recorded from \(ReadTime.withDay(date)).")
    }

    static var fromAnotherPlace: String {
        L("Before this change, the connection led to another database. What differs between the two is listed as a change too.")
    }
}

/// One routine of a change, beside the cards of the tables and views.
struct RoutineChangeCard: View {
    let row: RoutineChangeRow
    let model: SchemaHistoryModel
    /// Shows only its changes. Nil when that is so already.
    let filter: (() -> Void)?
    let reveal: (() -> Void)?
    @State private var failure: (any Error)?
    @State private var attempt = 0

    /// Known at once for a card that is scrolled back, so that it keeps its
    /// height. A card that is off the screen can live on, so it has no text of
    /// its own.
    private var text: Result<RoutineTextChange, any Error>? {
        model.knownText(of: row).map { .success($0) } ?? failure.map { .failure($0) }
    }

    var body: some View {
        SchemaChangeCard(
            name: RoutinesText.name(of: row.routine), caption: RoutineHistoryText.caption(of: row),
            symbol: RoutineHistoryText.symbol(row.kind), change: RoutineHistoryText.change(row.kind), filter: filter, reveal: reveal
        ) {
            if let turned = row.turned { Text(RoutineHistoryText.turned(turned)).font(.callout) }
            if !row.attributes.isEmpty {
                SchemaChangeAttributes(kind: .changed, attributes: row.attributes)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(row.attributes.map(SchemaChangeText.spoken).joined(separator: ". "))
            }
            if row.showsText { keptText }
        }
        .task(id: [attempt, model.texts.round]) { await readText() }
    }

    @ViewBuilder private var keptText: some View {
        switch text {
        case nil:
            HStack(spacing: BerryTheme.Space.sm) {
                ProgressView().controlSize(.small)
                SchemaHistoryNote(row.isGone ? L("Reading…") : L("Reading the changes…"))
            }
            .accessibilityElement(children: .combine)
        case .failure:
            SchemaHistoryNote(L("The kept texts could not be read."))
            Button(L("Try Again")) {
                failure = nil
                attempt += 1
            }
        case .success(let text):
            ForEach(RoutineHistoryText.notes(on: text, of: row), id: \.self) { SchemaHistoryNote($0) }
            if case .compared(let comparison, _) = text, comparison.showsDifference { ComparedTexts(comparison: comparison) }
            if case .last(let last) = text { ComparedText(L("Last kept text"), last.before) }
        }
    }

    private func readText() async {
        guard row.showsText else { return }
        let failure = await model.readText(of: row)
        if !Task.isCancelled { self.failure = failure }
    }
}

// MARK: - The window

extension WorkspaceViewModel {
    /// What the schema history reads about functions, procedures and triggers.
    var routineHistory: RoutineHistory {
        RoutineHistory(
            marks: { routine in try await self.readHistory([]) { try $0.changeMarks(profileID: $1, of: routine) } },
            rows: { changeID, routine in
                try await self.readHistory([]) {
                    try $0.changes(profileID: $1, changeID: changeID, of: routine, withTexts: false).map(RoutineChangeRow.init)
                }
            },
            text: { row in
                try await self.readHistory(.earlierGone) { reader, _ in try RoutineTextChange(row, texts: reader.texts(ofVersions: row.id)) }
            },
            recorded: { try await self.readHistory([]) { try $0.recorded(profileID: $1) } },
            gap: { routine in try await self.readHistory(nil) { try $0.unrecordedText(profileID: $1, of: routine) } },
            setting: RoutineHistory.Setting(driver: openProfile?.driver, keepsTexts: openProfile?.keepsRoutineTexts ?? true)
        )
    }

    /// Off the main actor. `empty` without a stored schema.
    private func readHistory<Value: Sendable>(
        _ empty: Value, _ work: @escaping @Sendable (RoutineReader, UUID) throws -> Value
    ) async throws -> Value {
        guard let profileID = schemaProfileID, let store else { return empty }
        return try await offMainActor { try work(RoutineReader(store: store), profileID) }
    }

    /// Opens the schema history of a function, procedure or trigger of the
    /// sidebar, or of its page. The list of the sidebar does not say which
    /// table a trigger is of, so its page is asked, and then the history. Where
    /// several can be meant the page opens, which has a way to each. One that
    /// the history does not hold is said to be not recorded.
    func showRoutineHistory(of object: SchemaObject) async {
        guard let kind = RoutineID.Kind(rawValue: object.kind.rawValue), let profileID = schemaProfileID else { return }
        func page() -> ObjectTabState? {
            if case .object(let state)? = tab(for: WorkspaceTab.objectID(of: object)) { state } else { nil }
        }
        if let chosen = page()?.chosen { return showHistory(of: chosen) }
        // The screen says it when the store cannot be read.
        let recorded = (try? await routineHistory.recorded()) ?? []
        let stored = (try? await storedRoutines())?.routines.map(\.id) ?? []
        guard schemaProfileID == profileID else { return }
        let meant = RoutineHistory.routines(of: object, in: recorded, stored: Set(stored))
        guard meant.count > 1 else {
            return showHistory(of: meant.first ?? RoutineID(kind: kind, name: object.name, database: object.database))
        }
        showObject(object, at: .overview)
        page()?.say(L("Several tables have a trigger of this name. Each has its own history."))
    }

    /// Opens the page of a routine. Nil when the sidebar lists neither it nor,
    /// for a trigger that is only in the list of its table, that table.
    func openingRoutine(_ routine: RoutineID) -> (() -> Void)? {
        let table = routine.table.map { SchemaObjectKey(database: $0.database, name: $0.name, kind: "table") }
        let own = listedObjects(named: routine.name).first { routine.isListed(as: $0) }
        guard let object = own ?? table.flatMap({ listedObject($0) }) else { return nil }
        return { [weak self] in
            self?.selectedObjectID = object.id
            self?.openRoutine(routine)
        }
    }
}
