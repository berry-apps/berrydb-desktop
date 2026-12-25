import BerryCore
import BerryGraph
import SwiftUI

/// What is to be compared. The other plan can turn out to be unreadable, and
/// the sheet then says so.
struct PlanComparisonRequest: Identifiable {
    let id = UUID()
    let shown: ComparedPlan
    let other: Result<ComparedPlan, KeptPlan.Problem>
    var otherPlace: ComparedPlan.Place
}

/// Two plans side by side, the older one first, with the steps that differ
/// marked.
struct PlanComparisonView: View {
    let request: PlanComparisonRequest
    let library: PlanLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var outcome: Result<PlanComparisonReading, PlanComparisonReading.Problem>?
    @State private var changes: (entries: [SchemaChangeGroup], isWhole: Bool)?
    /// Nil leaves it to the dates.
    @State private var isSwapped = false

    private let words = PlanComparisonText()

    var body: some View {
        VStack(spacing: 0) {
            switch outcome {
            case nil: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failure(let problem):
                let text = words.problem(problem)
                ContentUnavailableView(text.title, systemImage: "exclamationmark.triangle", description: text.detail.map { Text(verbatim: $0) })
            case .success(let reading): content(reading)
            }
            Divider()
            HStack {
                Button(L("Swap Before and After")) { isSwapped.toggle() }.disabled((try? outcome?.get()) == nil)
                Spacer()
                Button(L("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(BerryTheme.Space.md)
        }
        .frame(minWidth: 720, idealWidth: 1_040, minHeight: 440, idealHeight: 640)
        .task(id: isSwapped) { await read() }
    }

    /// The older plan is the one before. A plan without a date, which comes
    /// from a file, is taken for the older one.
    static func isBefore(_ other: ComparedPlan, _ shown: ComparedPlan) -> Bool {
        (other.takenAt ?? .distantPast) <= (shown.takenAt ?? .distantPast)
    }

    private func read() async {
        do throws(PlanComparisonReading.Problem) {
            let other: ComparedPlan
            do throws(KeptPlan.Problem) { other = try request.other.get() } catch { throw .plan(request.otherPlace, error) }
            let isFirst = Self.isBefore(other, request.shown) != isSwapped
            let (before, after) = isFirst ? (other, request.shown) : (request.shown, other)
            let reading = try await PlanComparisonReading.make(before, after, objects: library.objects)
            outcome = .success(reading)
            changes = await library.schemaChanges(between: before, and: after, tables: reading.tables).map { found in
                var groups = SchemaChangeGroups()
                groups.append(found.entries)
                return (groups.groups, found.isWhole)
            }
        } catch {
            outcome = .failure(error)
        }
    }

    @ViewBuilder
    private func content(_ reading: PlanComparisonReading) -> some View {
        let verdict = words.verdict(reading.comparison)
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            Text(verbatim: verdict.title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let detail = verdict.detail { Text(verbatim: detail).font(.callout) }
            if reading.comparison.comparesReadsOnly {
                note(L("The server describes the two kinds of plan in different forms, so only the reads of tables are compared."))
            }
            if reading.statementsDiffer {
                Label(L("The statements differ, so the plans need not do the same."), systemImage: "exclamationmark.triangle").font(.callout)
                HStack(alignment: .top, spacing: BerryTheme.Space.md) {
                    statement(reading.before.source.plan.statement)
                    statement(reading.after.source.plan.statement)
                }
            } else if reading.namesNoStatement {
                note(L("A plan file does not name its statement. Check that both plans are of the same one."))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(BerryTheme.Space.md)
        Divider()
        PlanComparisonRows(reading: reading, words: words)
        if let changes { schemaChanges(changes) }
    }

    private func note(_ text: String) -> some View { Text(verbatim: text).font(.callout).foregroundStyle(.secondary) }

    private func statement(_ text: String?) -> some View {
        ScrollView {
            Text(verbatim: text ?? "")
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(BerryTheme.Space.xs)
        }
        .frame(height: 56)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 5))
    }

    /// What the schema history recorded between the two saves.
    @ViewBuilder
    private func schemaChanges(_ changes: (entries: [SchemaChangeGroup], isWhole: Bool)) -> some View {
        Divider()
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Text(L("Recorded schema changes of these tables between the two plans")).font(.callout.weight(.semibold))
            if changes.entries.isEmpty {
                note(L("None were recorded."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Self.lines(changes.entries), id: \.self) { line in
                            Text(verbatim: line).font(.callout).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 90)
                .fixedSize(horizontal: false, vertical: true)
            }
            if !changes.isWhole { note(L("There are more changes than were read.")) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(BerryTheme.Space.md)
    }

    static func lines(_ groups: [SchemaChangeGroup]) -> [String] {
        groups.flatMap { group in
            let name = group.id.qualifiedName
            guard !group.rows.isEmpty else { return ["\(name): \(SchemaChangeText.caption(of: group))"] }
            return group.rows.map { "\(name): \(SchemaChangeText.spoken($0))" }
        }
    }
}

/// The steps of both plans, each beside the one it matches.
private struct PlanComparisonRows: View {
    let reading: PlanComparisonReading
    let words: PlanComparisonText

    private static let markWidth: CGFloat = 92

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: BerryTheme.Space.lg) {
                Color.clear.frame(width: Self.markWidth, height: 1)
                heading(L("Before"), reading.before)
                heading(L("After"), reading.after)
            }
            .padding(.horizontal, BerryTheme.Space.md)
            .padding(.vertical, BerryTheme.Space.sm)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(reading.comparison.rows.enumerated()), id: \.offset) { index, row in
                        line(row).background(index.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.03))
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    private func heading(_ title: String, _ side: PlanComparisonReading.Side) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: BerryTheme.Space.xs) {
                Text(verbatim: title).font(.callout.weight(.semibold))
                Text(verbatim: words.place(side.source.place)).font(.callout).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: BerryTheme.Space.sm)
                Text(L("Rows")).frame(width: PlanComparisonCell.rowsWidth, alignment: .trailing)
                Text(side.outline.basis == .time ? L("Time") : L("Cost")).frame(width: PlanComparisonCell.amountWidth, alignment: .trailing)
            }
            Text(verbatim: words.source(side.source, isMeasured: side.outline.isMeasured))
                .fixedSize(horizontal: false, vertical: true)
            if case .saved(let record) = side.source.place, let note = record.note { Text(verbatim: "“\(note)”").italic() }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func line(_ row: PlanComparison.Row) -> some View {
        let isChanged = row.change != .same
        let before = row.before.map { reading.before.outline.items[$0] }, after = row.after.map { reading.after.outline.items[$0] }
        return HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.lg) {
            HStack(spacing: BerryTheme.Space.xs) {
                Image(systemName: PlanComparisonText.symbol(row.change)).imageScale(.small)
                Text(verbatim: words.label(row.change))
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(isChanged ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            .frame(width: Self.markWidth, alignment: .leading)
            PlanComparisonCell(item: before, indentation: reading.before.outline.indentation, isMarked: isChanged)
            PlanComparisonCell(item: after, indentation: reading.after.outline.indentation, isMarked: isChanged)
        }
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, 3)
        .background(isChanged ? BerryTheme.accent.opacity(0.12) : .clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(row, before, after))
    }

    private func spoken(_ row: PlanComparison.Row, _ before: PlanOutline.Item?, _ after: PlanOutline.Item?) -> String {
        func side(_ title: String, _ item: PlanOutline.Item?) -> String? {
            item.map { "\(title): \($0.text.action) \($0.text.target)" }
        }
        let mark = row.change == .same ? L("Unchanged") : words.label(row.change)
        return [mark, side(L("Before"), before), side(L("After"), after)].compactMap(\.self).joined(separator: ", ")
    }
}

private struct PlanComparisonCell: View {
    let item: PlanOutline.Item?
    let indentation: CGFloat
    let isMarked: Bool

    static let rowsWidth: CGFloat = 64
    static let amountWidth: CGFloat = 72

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
            if let item {
                words(item)
                    .fontWeight(isMarked ? .semibold : .regular)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .padding(.leading, CGFloat(item.step.depth) * indentation)
                    .help(item.text.explanation.joined(separator: "\n") + "\n" + item.text.native)
                Spacer(minLength: BerryTheme.Space.sm)
                Text(verbatim: item.numbers?.rows ?? "").lineLimit(1).frame(width: Self.rowsWidth, alignment: .trailing)
                Text(verbatim: item.numbers?.amount ?? "").lineLimit(1).frame(width: Self.amountWidth, alignment: .trailing)
            }
        }
        .font(.callout)
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The index tells two reads of one table apart.
    private func words(_ item: PlanOutline.Item) -> Text {
        var target = item.text.target
        if case .named(let index, _) = item.step.object?.index, !item.text.action.contains(index) { target += " (\(index))" }
        return Text(verbatim: item.text.action) + Text(verbatim: "  " + target).foregroundStyle(.secondary)
    }
}
