import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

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
    let onAction: (ObjectAction) -> Void
    @ViewBuilder let missing: Missing
    @State private var scroller = PageScroller()

    private var object: SchemaObject { state.object }

    var body: some View {
        GeometryReader { geometry in
            // A scroll bar that always shows takes its width from the page.
            let isLegacy = NSScroller.preferredScrollerStyle == .legacy
            let bar = isLegacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
            let widths = ObjectListWidths(total: geometry.size.width - bar)
            if let detail {
                page(detail, widths)
            } else {
                VStack(spacing: 0) {
                    inPage(header(widths))
                    missing.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.trailing, bar)
            }
        }
    }

    private func page(_ detail: TableDetail, _ widths: ObjectListWidths) -> some View {
        ScrollView {
            inPage(
                LazyVStack(alignment: .leading, spacing: 0) {
                    header(widths)
                    ForEach(parts(of: detail)) { part in
                        partHeader(part, detail, widths)
                        rows(of: part, detail, widths)
                    }
                }
                .padding(.bottom, BerryTheme.Space.lg)
            )
        }
        .scrolledByKeys(scroller)
    }

    /// Within the margins of the page, and no wider than the eye can follow.
    private func inPage(_ content: some View) -> some View {
        content
            .padding(.horizontal, ObjectListWidths.margin)
            .frame(maxWidth: ObjectListWidths.widest, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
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
        let place = ObjectText.place(of: object, in: state.database)
        return VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Text(verbatim: object.name)
                    .font(.title2.weight(.semibold))
                    .fontDesign(.monospaced)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: place.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(place.joined(separator: ", "))
                if showsFacts, ObjectText.hasComments(state.driver) { comment }
            }
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            if showsFacts { factGrid(widths) }
        }
        .padding(.top, BerryTheme.Space.lg)
    }

    private func factGrid(_ widths: ObjectListWidths) -> some View {
        let facts = facts
        let countHelp = ObjectText.countHelp(on: state.driver, holdsUpStatements: state.countHoldsUpStatements)
        let column = GridItem(.flexible(maximum: ObjectListWidths.widestFact), spacing: ObjectListWidths.gap, alignment: .topLeading)
        return LazyVGrid(
            columns: Array(repeating: column, count: widths.factColumns(for: facts.count)), alignment: .leading, spacing: BerryTheme.Space.md
        ) {
            ForEach(facts) { fact in
                ObjectFactView(fact: fact, pageReadAt: state.readAt, countHelp: countHelp, isUsable: isUsable) { action in
                    switch action {
                    case .count: state.countRows()
                    case .stopCounting: state.stopCounting()
                    }
                }
            }
        }
    }

    /// It comes with the numbers, after the columns. One line has its place
    /// from the start, so that a comment does not push them down.
    private var comment: some View {
        let text = ObjectText.comment(of: object, on: state.driver, state.stats.value)
        return Text(verbatim: text ?? " ")
            .font(.callout)
            .accessibilityHidden(text == nil)
    }

    private var facts: [ObjectFact] {
        ObjectText.facts(
            of: object, on: state.driver, state.stats, isRead: state.readsStats, uncounted: state.uncounted, passed: state.passedRows
        )
    }

    // MARK: Lists

    private func partHeader(_ part: ObjectPart, _ detail: TableDetail, _ widths: ObjectListWidths) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: part.title(on: state.driver)).font(.headline)
                if let number = count(of: part, in: detail), number > 0 {
                    Text(verbatim: number.formatted())
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if part == .columns, !widths.isNarrow, !detail.columns.isEmpty { columnTitles(widths) }
            Divider()
        }
        .padding(.top, BerryTheme.Space.xl)
        .padding(.bottom, BerryTheme.Space.xs)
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
            if detail.columns.isEmpty { note(ObjectText.empty(part)) }
            ForEach(detail.columns.indices, id: \.self) { index in
                let column = detail.columns[index]
                ObjectColumnRow(column: column, role: ObjectText.role(of: column, in: detail, keys: state.keys.value), widths: widths)
                    .objectRow(index)
            }
        case .indexes:
            if detail.indexes.isEmpty { note(ObjectText.empty(part)) }
            ForEach(detail.indexes.indices, id: \.self) { index in
                ObjectIndexRow(index: detail.indexes[index], widths: widths)
                    .objectRow(index)
            }
        case .foreignKeys, .referencedBy:
            keyRows(of: part, widths)
        }
    }

    @ViewBuilder
    private func keyRows(of part: ObjectPart, _ widths: ObjectListWidths) -> some View {
        if let keys = state.keys.value {
            let list = part == .foreignKeys ? keys.outgoing : keys.incoming
            if list.isEmpty { note(ObjectText.empty(part)) }
            ForEach(list.indices, id: \.self) { index in
                ObjectKeyRow(
                    key: list[index], isIncoming: part == .referencedBy, object: object, widths: widths,
                    isUsable: isUsable, onAction: onAction
                )
                .objectRow(index)
            }
        } else if let failure = state.keys.failure {
            EvidenceLabel(mark: .notChecked, text: L("Not read: \(failure.message)"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        } else {
            note(state.keys.isReading ? L("Reading…") : L("Not read yet."))
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.vertical, 3)
    }

    private func columnTitles(_ widths: ObjectListWidths) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ObjectListWidths.gap) {
            title(L("Name"), widths.name)
            title(L("Type"), widths.type)
            title("NULL", ObjectListWidths.nullability)
            title(L("Default"), widths.defaultValue)
            title(L("Key"), widths.role)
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
    var middle: CGFloat { type + Self.nullability + Self.gap }
    var last: CGFloat { defaultValue + role + Self.gap }
}

private extension View {
    /// Every second row has a band, as in a table of the system, so that the
    /// eye keeps the row. It reaches a little beyond the text, which stays in
    /// line with the titles.
    func objectRow(_ index: Int) -> some View {
        let colors = NSColor.alternatingContentBackgroundColors, reach: CGFloat = 6
        return frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, reach)
            .background {
                if !index.isMultiple(of: 2), let band = colors.last {
                    RoundedRectangle(cornerRadius: BerryTheme.Radius.control).fill(Color(nsColor: band))
                }
            }
            .padding(.horizontal, -reach)
    }
}

private struct ObjectFactView: View {
    let fact: ObjectFact
    /// The time that the line at the bottom says.
    let pageReadAt: Date?
    let countHelp: String
    let isUsable: Bool
    let onAction: (ObjectFact.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            words
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(fact.spoken(besides: pageReadAt))
            // Beside the words, which are one element for VoiceOver.
            if let evidence = fact.evidence, let note { small(EvidenceButton(evidence: evidence, text: note)) }
            if let action = fact.action { button(action) }
        }
    }

    @ViewBuilder
    private func button(_ action: ObjectFact.Action) -> some View {
        Group {
            switch action {
            case .count:
                Button(fact.value == nil ? L("Count Rows") : L("Count Again")) { onAction(.count) }
                    .help(countHelp)
                    .disabled(!isUsable)
            case .stopCounting:
                Button(L("Stop Counting")) { onAction(.stopCounting) }
            }
        }
        .buttonStyle(.link)
        .font(.caption)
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
            if fact.evidence == nil, let note {
                small(Group {
                    if let mark = fact.mark {
                        EvidenceLabel(mark: mark, text: note)
                    } else {
                        Text(verbatim: note)
                    }
                })
            }
        }
    }

    private var note: String? { fact.detail(besides: pageReadAt) }

    private func small(_ content: some View) -> some View {
        content
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ObjectColumnRow: View {
    let column: ColumnInfo
    let role: String?
    let widths: ObjectListWidths

    private var type: String { column.declaredType.isEmpty ? L("No type") : column.declaredType }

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
        }
    }

    private var spoken: String {
        let start: String = column.defaultValue.map { L("Default") + ": " + $0 } ?? L("No default")
        let parts: [String?] = [column.name, type, ObjectText.nullability(column), start, role]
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
            Text(verbatim: role ?? "")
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
        let parts: [String?] = [type, ObjectText.nullability(column), value, role]
        return VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: column.name)
                .font(.callout)
                .fontDesign(.monospaced)
                .fontWeight(column.isPrimaryKey ? .semibold : .regular)
            Text(verbatim: parts.compactMap(\.self).joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Three values beside each other, or one under another in a narrow pane.
private struct ObjectListRow<First: View, Second: View, Third: View>: View {
    let widths: ObjectListWidths
    @ViewBuilder let first: First
    @ViewBuilder let second: Second
    @ViewBuilder let third: Third

    var body: some View {
        Group {
            if widths.isNarrow {
                VStack(alignment: .leading, spacing: 1) {
                    first
                    second
                    third.font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: ObjectListWidths.gap) {
                    first.frame(width: widths.name, alignment: .leading)
                    second.frame(width: widths.middle, alignment: .leading)
                    third.frame(width: widths.last, alignment: .leading)
                }
            }
        }
        .font(.callout)
        .padding(.vertical, 3)
    }
}

private struct ObjectIndexRow: View {
    let index: IndexInfo
    let widths: ObjectListWidths

    private var columns: String { ObjectText.columns(index.columns) }

    var body: some View {
        ObjectListRow(widths: widths) {
            code(index.name)
        } second: {
            code(columns)
        } third: {
            if index.isUnique { Text(L("Unique")).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([index.name, columns, index.isUnique ? L("Unique") : ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .contentShape(Rectangle())
        .contextMenu {
            Button(L("Copy Name")) { GridCopy.write(index.name, formulaProtected: false) }
        }
    }

    private func code(_ text: String) -> some View {
        Text(verbatim: text)
            .fontDesign(.monospaced)
            .lineLimit(2)
            .truncationMode(.middle)
            .help(text)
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
    private var ownColumns: String { ObjectText.columns(key.pairs.map(\.column)) }
    /// SQL Server does not name a table that the login may not see.
    private var isOtherKnown: Bool { isIncoming || key.isTargetKnown }

    var body: some View {
        ObjectListRow(widths: widths) {
            if isIncoming { link } else { code(ownColumns) }
        } second: {
            if isIncoming {
                code(ownColumns + referencedSuffix).accessibilityLabel(spokenColumns)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
                    Text(verbatim: "→").foregroundStyle(.secondary).accessibilityLabel(L("refers to"))
                    link
                    if let referenced = ObjectText.referenced(by: key) { code(referenced) }
                }
            }
        } third: {
            let rules = ObjectText.rules(of: key)
            Text(verbatim: rules)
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
            Button { onAction(.showDetails(other)) } label: {
                Text(verbatim: name)
                    .fontDesign(.monospaced)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.link)
            .disabled(!isUsable)
            .help(L("Show the details of \(name)"))
        } else {
            Text(L("A table that your login may not see")).foregroundStyle(.secondary)
        }
    }

    private func code(_ text: String) -> some View {
        Text(verbatim: text)
            .fontDesign(.monospaced)
            .lineLimit(2)
            .truncationMode(.middle)
            .help(text)
    }
}
