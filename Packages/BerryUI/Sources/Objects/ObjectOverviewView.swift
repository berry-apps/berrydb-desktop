import AppKit
import BerryCore
import BerryDriverKit
import BerryGraph
import SwiftUI

/// The place of the panel of a count on the page.
private struct CountPlace: Hashable {}

/// The page of a table or view: what it is, its numbers, and its columns,
/// indexes and keys. The lists are lazy, since a table can have more than a
/// thousand columns and be referred to by as many others.
///
/// The name stands there from the first moment. Until the columns are read,
/// `missing` takes the place of the lists, and the header stays where it is
/// when they come.
struct ObjectOverviewView<Missing: View>: View {
    let state: ObjectTabState
    let detail: TableDetail?
    /// Whether another tab can be opened from here.
    let isUsable: Bool
    /// See `ObjectTabView.openFindings`.
    var openFindings: Int?
    var routineReading = RoutineReadingNotice()
    @State var scroller = PageScroller()
    let onAction: (ObjectAction) -> Void
    @ViewBuilder let missing: Missing
    @Environment(\.isReadOnlyConnection) private var isReadOnly
    /// Counts up with each click on the button, whose panel then comes into
    /// view.
    @State private var openedCounts = 0
    /// `PageScroller.timesMoved` at that click.
    @State private var movesAtCount = 0
    @FocusState private var isCountFocused: Bool
    @AccessibilityFocusState private var isCountSpoken: Bool
    @AccessibilityFocusState private var spokenColumn: String?
    /// The page can go to a column twice, and a person who listens has gone on
    /// by the second time. Nil once the search is over.
    @State private var lastSpoken: String?

    private var object: SchemaObject { state.object }

    var body: some View {
        ObjectPageFrame { widths, bar in
            if let detail {
                page(detail, widths)
            } else {
                VStack(spacing: 0) {
                    header(widths).inObjectPage()
                    missing.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.trailing, bar)
            }
        }
    }

    private func page(_ detail: TableDetail, _ widths: ObjectListWidths) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    header(widths)
                    ForEach(parts(of: detail)) { part in
                        partHeader(part, detail, widths)
                        rows(of: part, detail, widths)
                    }
                    if let stored = state.routinesUsing {
                        TableRoutinesSection(
                            stored: stored, object: object, driver: state.driver, widths: widths, isUsable: isUsable,
                            reading: routineReading, onAction: onAction
                        )
                    }
                }
                .padding(.bottom, BerryTheme.Space.lg)
                .inObjectPage()
            }
            // Its keys belong to the text while one is typed.
            .scrolledByKeys(scroller, isOn: state.names?.draft == nil) { state.endSeeking() }
            // Below the facts it can be out of sight, and it grows once it
            // is known what the count takes.
            .onChange(of: [openedCounts, state.rowCount?.cost == nil ? 0 : 1]) { former, now in
                guard state.rowCount != nil else { return }
                if former[0] != now[0] {
                    movesAtCount = scroller.timesMoved
                } else if movesAtCount != scroller.timesMoved || state.names?.draft != nil || state.columnGoal != nil {
                    // The person has gone on while the server was asked.
                    return
                }
                state.endSeeking()
                Task { await scroller.bring(CountPlace(), by: proxy) }
            }
            .onChange(of: state.names?.draft) { former, draft in
                guard let draft else { return }
                // Comments that come later must not take away the row in which
                // a person types.
                if state.columnGoal != nil { scroller.stop() }
                state.endSeeking()
                // Tab opens the text of a row that may not be made yet.
                guard draft.spot != former?.spot,
                      let place = detail.columns.firstIndex(where: { $0.name == draft.spot.column })
                else { return }
                Task { await scroller.bring(ListRow(list: ObjectPart.columns, place: place), by: proxy) }
            }
            // It ends with the page, which is made anew when its tab comes back
            // and goes to the column then.
            .task(id: state.columnGoal) { await goToColumn(by: proxy) }
        }
    }

    /// Once the column was in sight the page stays, until the comments are
    /// there.
    private func goToColumn(by proxy: ScrollViewProxy) async {
        guard let goal = state.columnGoal else {
            lastSpoken = nil
            return
        }
        let row = ListRow(list: ObjectPart.columns, place: goal.place)
        guard let isThere = await scroller.bring(row, anchor: .center, by: proxy), state.columnGoal == goal else { return }
        if isThere, lastSpoken != state.soughtColumn { (spokenColumn, lastSpoken) = (state.soughtColumn, state.soughtColumn) }
        if goal.isSettled { state.endSeeking() }
    }

    /// A view has no keys of its own, and only a materialized one has
    /// indexes.
    private func parts(of detail: TableDetail) -> [ObjectPart] {
        if object.kind == .table { return state.hasForeignKeys ? ObjectPart.allCases : [.columns, .indexes] }
        return detail.indexes.isEmpty ? [.columns] : [.columns, .indexes]
    }

    // MARK: What it is

    /// Without the columns only while they are read: nothing is known about
    /// an object that could not be.
    private var showsFacts: Bool { detail != nil || (state.detail.isReading && !state.isGone) }

    private func header(_ widths: ObjectListWidths) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                ObjectPageName(name: object.name)
                if let names { AnnotationValueView(editor: names, spot: .init(column: nil, field: .displayName), name: object.name, font: .title3) }
                // Beside it, since the number can come later and would push the
                // columns down on a line of its own.
                HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.md) {
                    placeLine
                    if let openFindings { findingsButton(openFindings) }
                }
                if let names {
                    AnnotationValueView(editor: names, spot: .init(column: nil, field: .description), name: object.name, font: .callout)
                }
                if showsFacts, showsComment { comment }
                if let names {
                    AnnotationStrayField(editor: names)
                    AnnotationStandingView(editor: names, column: nil)
                    AnnotationReachLine(editor: names)
                }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            if showsFacts {
                let change = state.history.flatMap { ObjectText.change(in: $0, on: state.driver) }
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    factGrid(widths, change)
                    // Where there is no change to tell, one line is enough.
                    if let change, !change.tellsOfNumber { changeNote(change) }
                }
                if let count = state.rowCount {
                    ReadingPanel(count, onClose: closeCount) { howCounted($0) }.bentoCard().id(CountPlace())
                        .comesIntoSight(as: CountPlace(), of: scroller)
                }
            }
        }
        .padding(.top, BerryTheme.Space.lg)
    }

    /// The keyboard goes back to where the panel was opened, which can be used
    /// again only after the next drawing.
    private func closeCount() {
        state.closeRowCount()
        Task { (isCountFocused, isCountSpoken) = (true, true) }
    }

    /// Without the number, which stands with the facts above. A count that
    /// could not look at the table once more is worth as little as a sample,
    /// but nobody chose one: why it ended stands above.
    @ViewBuilder
    private func howCounted(_ result: ReadingResult) -> some View {
        if result.isOver, let number = result.number(.rows), number.value != nil {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                if result.end == .finished { Text(verbatim: EvidenceText.summary(of: number.evidence)) }
                if number.evidence.readFrom != nil, let note = Self.howRead(number.evidence) {
                    Text(databaseText: note).font(.caption).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func howRead(_ evidence: Evidence) -> String? {
        evidence.count == .sample ? EvidenceText.times(of: evidence) : EvidenceText.note(on: evidence)
    }

    @ViewBuilder
    private func changeNote(_ change: ObjectFact) -> some View {
        if let mark = change.mark, let reason = change.reason {
            let question = L("Why is this not recorded?")
            MarkButton(mark: mark, text: change.spoken(), question: question, spoken: change.spoken()) {
                MarkPanel(question: question, answer: reason)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            MarkedNote(mark: change.mark, text: change.spoken())
        }
    }

    /// Nil until the names and the columns are read, or the columns cannot be,
    /// and where none can be kept.
    private var names: AnnotationEditor? {
        guard detail != nil || (state.detail.failure != nil && !state.isGone), let names = state.names, names.isAvailable else { return nil }
        return names
    }

    private func findingsButton(_ count: Int) -> some View {
        Button(count == 1 ? L("1 open finding") : L("\(count) open findings")) { onAction(.showFindings) }
            .buttonStyle(.link)
            .font(.callout)
            .fixedSize()
            .disabled(!isUsable)
            .help(L("Show what the checks found about this table"))
    }

    private var placeLine: some View {
        let text = ObjectPlaceText(object: object, database: state.database)
        return Group {
            if let names {
                AnnotationToggle(editor: names) { text }
            } else {
                text
            }
        }
        .font(.callout)
    }

    private func factGrid(_ widths: ObjectListWidths, _ change: ObjectFact?) -> some View {
        let facts = facts + [change].compactMap(\.self).filter(\.tellsOfNumber)
        let column = GridItem(.flexible(maximum: ObjectListWidths.widestFact), spacing: ObjectListWidths.gap, alignment: .topLeading)
        return LazyVGrid(
            columns: Array(repeating: column, count: widths.factColumns(for: facts.count)), alignment: .leading, spacing: BerryTheme.Space.md
        ) {
            ForEach(facts) { fact in
                ObjectFactView(
                    fact: fact, pageReadAt: state.readAt, canCount: isUsable && detail != nil && state.rowCount == nil,
                    isCountFocused: $isCountFocused, isCountSpoken: $isCountSpoken
                ) {
                    state.countRows()
                    openedCounts += 1
                }
            }
        }
    }

    private func canEditComment(ofColumn column: String?) -> Bool {
        !isReadOnly && ObjectText.takesComment(object, column: column, on: state.driver)
    }

    /// Not where none can be, as on a view of MySQL, unless the server gives
    /// one all the same.
    private var showsComment: Bool {
        guard ObjectText.hasComments(state.driver) else { return false }
        if case .text = state.comment { return true }
        return ObjectText.takesComment(object, column: nil, on: state.driver)
    }

    /// It comes with those of the columns, after the numbers. One line has its place
    /// from the start, so that a comment does not push them down. The words
    /// name the database, since the names beside them are kept in BerryDB.
    private var comment: some View {
        let reading = state.comment, why = state.whyNoComment
        let isRead = reading != .notRead || why != nil
        let description = names?.entry(.init(column: nil, field: .description))?.value
        let words = switch reading {
        case .text(let text): CommentText.onPage(text, description: description)
        case .absent: CommentText.onPage(nil, description: description)
        case .notRead: why.map { CommentText.notRead($0) } ?? " "
        }
        return AnnotationLine(words, mark: why == nil ? nil : .notChecked, font: .callout) {
            if canEditComment(ofColumn: nil) {
                Button(CommentText.edit(isAbsent: reading == .absent || !isRead)) { onAction(.editComment(column: nil)) }
                    .help(L("Change the comment in the database. The statement is shown before it runs."))
                    .disabled(!isUsable)
            }
        }
        .opacity(isRead ? 1 : 0)
        .disabled(!isRead)
        .accessibilityHidden(!isRead)
    }

    private var facts: [ObjectFact] {
        ObjectText.facts(
            of: object, on: state.driver, state.stats, isRead: state.readsStats, uncounted: state.uncounted, passed: state.passedRows,
            counted: state.counted, columns: detail?.columns, canCount: state.canCountRows
        )
    }

    // MARK: Lists

    private func partHeader(_ part: ObjectPart, _ detail: TableDetail, _ widths: ObjectListWidths) -> some View {
        ObjectPartHeader(title: part.title(on: state.driver), number: count(of: part, in: detail)) {
            if part == .columns, !widths.isNarrow, !detail.columns.isEmpty { columnTitles(widths) }
        }
    }

    /// Nil while it is not known.
    private func count(of part: ObjectPart, in detail: TableDetail) -> Int? {
        switch part {
        case .columns: detail.columns.count
        case .indexes: detail.indexes.count
        case .foreignKeys: state.keys.value?.outgoing.count
        case .referencedBy: state.keys.value?.incoming.count
        }
    }

    @ViewBuilder
    private func rows(of part: ObjectPart, _ detail: TableDetail, _ widths: ObjectListWidths) -> some View {
        switch part {
        case .columns:
            if detail.columns.isEmpty { ObjectPartNote(ObjectText.empty(part)) }
            if !detail.columns.isEmpty, let reason = state.whyNoComments {
                MarkedNote(mark: .notChecked, text: AnnotationScreenText.noComments(reason))
            }
            if !detail.columns.isEmpty {
                ForEach(state.sourceNotes, id: \.text) { MarkedNote(mark: $0.mark, text: $0.text) }
                if state.offersSources { sourcesOffer }
                ForEach(state.notesInPlace, id: \.text) { MarkedNote(mark: $0.mark, text: $0.text).hidden() }
            }
            ForEach(ListRow.rows(of: part, detail.columns.count)) { row in
                let column = detail.columns[row.place], isSought = column.name == state.soughtColumn
                VStack(alignment: .leading, spacing: 0) {
                    ObjectColumnRow(
                        column: column, role: ObjectText.role(of: column, in: detail, keys: state.keys.value),
                        source: state.source(ofColumn: column.name), widths: widths,
                        hasNoComment: state.comment(ofColumn: column.name) == .absent,
                        onEditComment: canEditComment(ofColumn: column.name) ? { onAction(.editComment(column: column.name)) } : nil,
                        sourceTable: state.sourceTable(ofColumn: column.name), onShowSource: { onAction(.showDetails($0)) },
                        isUsable: isUsable
                    )
                    .accessibilityAddTraits(isSought ? .isSelected : [])
                    .accessibilityFocused($spokenColumn, equals: column.name)
                    // SQLite allows a column without a name, which can have
                    // no text.
                    if !column.name.isEmpty { AnnotationColumnLines(state: state, editor: names, column: column.name) }
                }
                .objectRow(row.place, isMarked: isSought)
                .comesIntoSight(as: row, of: scroller)
            }
        case .indexes:
            if detail.indexes.isEmpty { ObjectPartNote(ObjectText.empty(part)) }
            ForEach(ListRow.rows(of: part, detail.indexes.count)) { row in
                let index = detail.indexes[row.place]
                ObjectIndexRow(index: index, use: state.history.flatMap { ObjectText.use(of: index, in: $0) }, widths: widths)
                    .objectRow(row.place)
            }
            if let history = state.history, let text = ObjectText.useNote(for: detail.indexes, in: history) { ObjectPartNote(text) }
        case .foreignKeys, .referencedBy:
            keyRows(of: part, widths)
        }
    }

    @ViewBuilder
    private func keyRows(of part: ObjectPart, _ widths: ObjectListWidths) -> some View {
        if let keys = state.keys.value {
            let list = part == .foreignKeys ? keys.outgoing : keys.incoming
            if list.isEmpty { ObjectPartNote(ObjectText.empty(part)) }
            ForEach(ListRow.rows(of: part, list.count)) { row in
                ObjectKeyRow(
                    key: list[row.place], isIncoming: part == .referencedBy, object: object, widths: widths,
                    isUsable: isUsable, onAction: onAction
                )
                .objectRow(row.place)
            }
            if list.contains(where: { !$0.isWhole }) { MarkedNote(mark: .notChecked, text: ObjectText.hiddenKeyColumns()) }
        } else if let failure = state.keys.failure {
            EvidenceLabel(mark: .notChecked, text: FindingWords.reason(.failed(failure.message)))
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        } else {
            ObjectPartNote(state.keys.isReading ? L("Reading…") : L("Not read yet."))
        }
    }

    private var sourcesOffer: some View {
        AnnotationLine(ViewColumnText.notReadAgain, mark: .notChecked) {
            Button(L("Read Now")) { state.read() }.disabled(!isUsable || state.isReading)
        }
    }

    private func columnTitles(_ widths: ObjectListWidths) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ObjectListWidths.gap) {
            title(L("Name"), widths.name)
            title(L("Type"), widths.type)
            title("NULL", ObjectListWidths.nullability)
            title(L("Default"), widths.defaultValue)
            title(state.showsSources ? L("Source") : L("Key"), widths.role)
        }
        .accessibilityHidden(true)
    }

    private func title(_ text: String, _ width: CGFloat) -> some View {
        Text(verbatim: text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: width, alignment: .leading)
    }
}

/// Gives a page the widths of its lists, and the width of the scroll bar.
struct ObjectPageFrame<Content: View>: View {
    @ViewBuilder let content: (ObjectListWidths, CGFloat) -> Content

    var body: some View {
        GeometryReader { geometry in
            // A scroll bar that always shows takes its width from the page.
            let isLegacy = NSScroller.preferredScrollerStyle == .legacy
            let bar = isLegacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
            content(ObjectListWidths(total: geometry.size.width - bar), bar)
        }
    }
}

struct ObjectPageName: View {
    let name: String

    var body: some View {
        Text(databaseText: name)
            .font(.title2.weight(.semibold))
            .fontDesign(.monospaced)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The kind, the schema and the database, below the name.
struct ObjectPlaceText: View {
    let object: SchemaObject
    let database: String

    var body: some View {
        let place = ObjectText.place(of: object, in: database)
        Text(databaseText: place.joined(separator: " · "))
            .foregroundStyle(.secondary)
            .accessibilityLabel(place.joined(separator: ", "))
    }
}

/// The title of a list on the page, with what stands between it and the line.
struct ObjectPartHeader<Titles: View>: View {
    let title: String
    /// Nil while it is not known.
    var number: Int?
    @ViewBuilder let titles: Titles

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(databaseText: title).font(.headline)
                if let number, number > 0 {
                    Text(verbatim: number.formatted())
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            titles
            Divider()
        }
        .padding(.top, BerryTheme.Space.xl)
        .padding(.bottom, BerryTheme.Space.xs)
    }
}

extension ObjectPartHeader where Titles == EmptyView {
    init(title: String, number: Int? = nil) { self.init(title: title, number: number) {} }
}

/// Words in place of a list, or below it.
struct ObjectPartNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(databaseText: text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.vertical, 3)
    }
}

/// A name in the database.
struct ObjectCode: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(databaseText: text)
            .fontDesign(.monospaced)
            .lineLimit(2)
            .truncationMode(.middle)
            .help(text)
    }
}

/// A name that opens the page of what it names.
struct ObjectLink: View {
    let name: String
    let isUsable: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Text(databaseText: name)
                .fontDesign(.monospaced)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.link)
        .disabled(!isUsable)
        .help(L("Show the details of \(name)"))
    }
}

/// The widths of the lists on the page. Rows are made one by one as they come
/// into view, so they cannot find a common width themselves.
struct ObjectListWidths: Equatable {
    static let margin = BerryTheme.Space.md
    static let gap = BerryTheme.Space.md
    /// Wider, and the eye loses the row on its way.
    static let widest: CGFloat = 1_100
    static let nullability: CGFloat = 72
    /// The value of a fact on one line, and its note on two or three.
    static let narrowestFact: CGFloat = 130
    static let widestFact: CGFloat = 260

    /// One value under another instead of beside it.
    let isNarrow: Bool
    private let inner: CGFloat
    let name: CGFloat
    let type: CGFloat
    let defaultValue: CGFloat
    let role: CGFloat

    init(total: CGFloat) {
        inner = max(0, min(total, Self.widest) - 2 * Self.margin)
        isNarrow = inner < 600
        let shared = max(0, inner - Self.nullability - 4 * Self.gap)
        name = (shared * 0.30).rounded(.down)
        type = (shared * 0.25).rounded(.down)
        defaultValue = (shared * 0.23).rounded(.down)
        role = (shared * 0.22).rounded(.down)
    }

    /// As many facts in a line as there is room for, at least one.
    func factColumns(for count: Int) -> Int {
        let fitting = Int((inner + Self.gap) / (Self.narrowestFact + Self.gap))
        return max(1, min(count, fitting))
    }

    /// The second and third column of a list with three.
    private var middle: CGFloat { type + Self.nullability + Self.gap }
    private var last: CGFloat { defaultValue + role + Self.gap }

    var ofKeys: [CGFloat] { [name, middle, last] }

    /// A label, and all the rest for its value.
    var ofProperties: [CGFloat] { [name, middle + last, 0] }

    /// All that the last one can say of an index is one word, so the names
    /// and the columns share the rest of its room.
    var ofIndexes: [CGFloat] {
        let free = max(0, (last - Self.nullability) / 2).rounded(.down)
        return [name + free, middle + free, Self.nullability]
    }
}

extension View {
    /// Within the margins of the page, and no wider than the eye can follow.
    func inObjectPage() -> some View {
        padding(.horizontal, ObjectListWidths.margin)
            .frame(maxWidth: ObjectListWidths.widest, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Every second row has a band, as in a table of the system, so that the
    /// eye keeps the row. It reaches a little beyond the text, which stays in
    /// line with the titles.
    func objectRow(_ index: Int, isMarked: Bool = false) -> some View {
        let band = index.isMultiple(of: 2) ? nil : NSColor.alternatingContentBackgroundColors.last.map { Color(nsColor: $0) }
        let fill = isMarked ? Color.accentColor.opacity(0.15) : band, reach: CGFloat = 6
        return frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, reach)
            .background {
                if let fill { RoundedRectangle(cornerRadius: BerryTheme.Radius.control).fill(fill) }
            }
            .padding(.horizontal, -reach)
    }
}

/// Small words, with a mark where they are about a number or its absence.
struct MarkedNote: View {
    let mark: EvidenceMark?
    let text: String

    var body: some View {
        Group {
            if let mark {
                EvidenceLabel(mark: mark, text: text, alignment: .firstTextBaseline)
            } else {
                Text(databaseText: text)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ObjectFactView: View {
    let fact: ObjectFact
    /// The time that the line at the bottom says.
    let pageReadAt: Date?
    let canCount: Bool
    let isCountFocused: FocusState<Bool>.Binding
    let isCountSpoken: AccessibilityFocusState<Bool>.Binding
    let onCount: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            words
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(fact.spoken(besides: pageReadAt))
            // Beside the words, which are one element for VoiceOver.
            if let evidence = fact.evidence, let note {
                EvidenceButton(evidence: evidence, text: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(fact.others.enumerated()), id: \.offset) { _, other in
                if let evidence = other.evidence {
                    EvidenceButton(evidence: evidence, text: other.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    MarkedNote(mark: nil, text: other.text)
                }
            }
            if fact.action == .count {
                Button(L("Count Rows…"), action: onCount)
                    .help(L("Shows first what a count of the rows takes"))
                    .disabled(!canCount)
                    .focused(isCountFocused)
                    .accessibilityFocused(isCountSpoken)
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: fact.label)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let value = fact.value {
                Text(verbatim: value)
                    .font(.title3)
                    .monospacedDigit()
                    .textSelection(.enabled)
            }
            if fact.evidence == nil, let note { MarkedNote(mark: fact.mark, text: note) }
        }
    }

    private var note: String? { fact.detail(besides: pageReadAt) }
}

private struct ObjectColumnRow: View {
    let column: ColumnInfo
    let role: String?
    /// Where the column of a view comes from.
    let source: String?
    let widths: ObjectListWidths
    let hasNoComment: Bool
    /// Nil where the column can have no comment, or nothing may be changed.
    let onEditComment: (() -> Void)?
    let sourceTable: TableRef?
    let onShowSource: (TableRef) -> Void
    let isUsable: Bool

    private var type: String { column.declaredType.isEmpty ? L("No type") : column.declaredType }
    /// Where no title stands above it.
    private var titledSource: String? { source.map { L("Source") + ": " + $0 } }

    var body: some View {
        Group {
            if widths.isNarrow { narrow } else { wide }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .contentShape(Rectangle())
        .contextMenu {
            Button(L("Copy Name")) { GridCopy.write(column.name, formulaProtected: false) }
            Button(L("Copy Type")) { GridCopy.write(column.declaredType, formulaProtected: false) }
                .disabled(column.declaredType.isEmpty)
            if let sourceTable {
                Button(L("Show the details of \(sourceTable.name)")) { onShowSource(sourceTable) }.disabled(!isUsable)
            }
            if let onEditComment {
                Divider()
                Button(CommentText.edit(isAbsent: hasNoComment), action: onEditComment).disabled(!isUsable)
            }
        }
    }

    private var spoken: String {
        let start: String = column.defaultValue.map { L("Default") + ": " + $0 } ?? L("No default")
        let parts: [String?] = [column.name, type, ObjectText.nullability(column), start, role, titledSource]
        return parts.compactMap(\.self).joined(separator: ", ")
    }

    private var wide: some View {
        HStack(alignment: .firstTextBaseline, spacing: ObjectListWidths.gap) {
            cell(column.name, widths.name).fontWeight(column.isPrimaryKey ? .semibold : .regular)
            cell(type, widths.type)
            cell(ObjectText.nullability(column), ObjectListWidths.nullability)
                .foregroundStyle(column.isNullable ? .secondary : .primary)
            cell(column.defaultValue ?? "", widths.defaultValue)
            // On a second line where the pane is only just wide enough for a
            // table: some languages need more room than English.
            Text(databaseText: source ?? role ?? "")
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: widths.role, alignment: .leading)
        }
        .font(.callout)
        .lineLimit(1)
    }

    private func cell(_ text: String, _ width: CGFloat) -> some View {
        Text(verbatim: text)
            .fontDesign(.monospaced)
            .truncationMode(.middle)
            .help(text)
            .frame(width: width, alignment: .leading)
    }

    private var narrow: some View {
        let value: String? = column.defaultValue.map { L("Default") + " " + $0 }
        let parts: [String?] = [type, ObjectText.nullability(column), value, role, titledSource]
        return VStack(alignment: .leading, spacing: 1) {
            Text(databaseText: column.name)
                .font(.callout)
                .fontDesign(.monospaced)
                .fontWeight(column.isPrimaryKey ? .semibold : .regular)
            Text(databaseText: parts.compactMap(\.self).joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Three values beside each other, or one under another in a narrow pane.
struct ObjectListRow<First: View, Second: View, Third: View>: View {
    let isNarrow: Bool
    let widths: [CGFloat]
    @ViewBuilder let first: First
    @ViewBuilder let second: Second
    @ViewBuilder let third: Third

    var body: some View {
        Group {
            if isNarrow {
                VStack(alignment: .leading, spacing: 1) {
                    first
                    second
                    third.font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: ObjectListWidths.gap) {
                    first.frame(width: widths[0], alignment: .leading)
                    second.frame(width: widths[1], alignment: .leading)
                    third.frame(width: widths[2], alignment: .leading)
                }
            }
        }
        .font(.callout)
        .padding(.vertical, 3)
    }
}

private struct ObjectIndexRow: View {
    let index: IndexInfo
    /// What is known about its scans, when that is worth a line.
    let use: String?
    let widths: ObjectListWidths

    private var columns: String { ObjectText.columns(index.columns) }

    private var spoken: String {
        let parts: [String?] = [index.name, columns, index.isUnique ? L("Unique") : nil, use.map(ObjectText.spoken)]
        return parts.compactMap(\.self).joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ObjectListRow(isNarrow: widths.isNarrow, widths: widths.ofIndexes) {
                ObjectCode(index.name)
            } second: {
                ObjectCode(columns)
            } third: {
                if index.isUnique { Text(L("Unique")).foregroundStyle(.secondary) }
            }
            if let use { MarkedNote(mark: nil, text: use).padding(.bottom, 3) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
        .contentShape(Rectangle())
        .contextMenu {
            Button(L("Copy Name")) { GridCopy.write(index.name, formulaProtected: false) }
        }
    }
}

/// A foreign key, with the table at its other end as a link to that table's
/// tab.
private struct ObjectKeyRow: View {
    let key: ForeignKeyConstraint
    /// The key is one of the other table and refers to this one.
    let isIncoming: Bool
    let object: SchemaObject
    let widths: ObjectListWidths
    let isUsable: Bool
    let onAction: (ObjectAction) -> Void

    private var other: TableRef { isIncoming ? key.source : key.target }
    private var name: String { ObjectText.name(of: other, besides: object) }
    private var ownColumns: String { ObjectText.columns(key.pairs.map(\.column), of: key) }
    /// SQL Server does not name a table that the login may not see.
    private var isOtherKnown: Bool { isIncoming || key.isTargetKnown }

    var body: some View {
        ObjectListRow(isNarrow: widths.isNarrow, widths: widths.ofKeys) {
            if isIncoming { link } else { ObjectCode(ownColumns) }
        } second: {
            if isIncoming {
                ObjectCode(ownColumns + referencedSuffix).accessibilityLabel(spokenColumns)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
                    Text(verbatim: "→").foregroundStyle(.secondary).accessibilityLabel(L("refers to"))
                    link
                    if let referenced = ObjectText.referenced(by: key) { ObjectCode(referenced) }
                }
            }
        } third: {
            let rules = ObjectText.rules(of: key)
            Text(databaseText: rules)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .help(rules)
        }
        .contextMenu {
            if isOtherKnown {
                Group {
                    Button(L("Show Details")) { onAction(.showDetails(other)) }
                    Button(L("Open Data")) { onAction(.openData(other)) }
                    Button(L("Open Diagram")) { onAction(.openDiagram(other)) }
                }
                .disabled(!isUsable)
                Divider()
                Button(L("Copy Name")) { GridCopy.write(other.name, formulaProtected: false) }
            }
        }
    }

    /// The columns of this table that the other one refers to.
    private var referencedSuffix: String { ObjectText.referenced(by: key).map { " → " + $0 } ?? "" }

    /// The same without the arrow, which VoiceOver would read as a symbol.
    private var spokenColumns: String {
        guard let referenced = ObjectText.referenced(by: key) else { return ownColumns }
        return ownColumns + " " + L("refers to") + " " + referenced
    }

    @ViewBuilder
    private var link: some View {
        if isOtherKnown {
            ObjectLink(name: name, isUsable: isUsable) { onAction(.showDetails(other)) }
        } else {
            Text(L("A table that your login may not see")).foregroundStyle(.secondary)
        }
    }
}
