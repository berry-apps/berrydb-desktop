import BerryCore
import BerryGraph
import SwiftUI

/// The script for the differences of a comparison: what it holds on the left,
/// its statements on the right. It can be taken along and is never run here.
struct SchemaScriptView: View {
    @Bindable var model: SchemaScriptModel
    let compareAgain: () -> Void

    /// The difference whose statements are marked.
    @State private var marked: SchemaScriptItem.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.isOutdated { outdated }
            if let notice = model.notice {
                Label(notice, systemImage: "exclamationmark.triangle").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal).padding(.vertical, BerryTheme.Space.sm)
                Divider()
            }
            if model.phase == .comparing {
                ProgressView(L("Looking at what can be written…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    choices.frame(minWidth: 240, idealWidth: 320, maxWidth: 380)
                    Divider()
                    script.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                footer.padding(.horizontal).padding(.vertical, BerryTheme.Space.sm)
            }
        }
        .task { await model.appear() }
    }

    private var outdated: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: BerryTheme.Space.sm) {
                Label(
                    L("This script is outdated: the target changed after it was compared."),
                    systemImage: "exclamationmark.triangle"
                )
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(L("Compare Again")) { compareAgain() }
            }
            .font(.callout)
            .padding(.horizontal).padding(.vertical, BerryTheme.Space.sm)
            Divider()
        }
    }

    // MARK: What it holds

    private var choices: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                WrappingBar(spacing: BerryTheme.Space.xs, startsAtLeading: true) {
                    Button(L("Select All")) { model.chooseAll() }
                    Button(L("Deselect All")) { model.chooseNone() }
                    Text(L("Selected: \(model.chosen.count)")).font(.caption).foregroundStyle(.secondary)
                }
                if model.deletingLeftOut > 0 {
                    Text(L("Not selected because they delete data or need a change that does: \(model.deletingLeftOut). Select each one yourself."))
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(BerryTheme.Space.sm)
            Divider()
            ScrollViewReader { scroll in
                List {
                    ForEach(model.groups) { group in
                        Section(group.id.qualifiedName) {
                            ForEach(group.items) { item in choice(item).id(item.id) }
                        }
                    }
                }
                .accessibilityLabel(L("Differences for the script"))
                .onChange(of: marked) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
        }
    }

    private func choice(_ item: SchemaScriptItem) -> some View {
        let isChosen = Binding(get: { model.chosen.contains(item.id) }, set: { model.set(item, isChosen: $0) })
        let obstacle = model.obstacle(of: item)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: BerryTheme.Space.xs) {
                Toggle(SchemaScriptText.title(item), isOn: isChosen)
                    .toggleStyle(.checkbox)
                    .disabled(item.obstacle != nil)
                    .fontWeight(marked == item.id ? .semibold : .regular)
                Spacer(minLength: 0)
                if isChosen.wrappedValue, obstacle == nil {
                    Button { marked = item.id } label: { Image(systemName: "arrow.right.circle") }
                        .buttonStyle(.borderless)
                        .iconName(L("Show its statements"), spoken: L("Show the statements for \(SchemaScriptText.title(item))"))
                }
            }
            if item.deletesData, obstacle == nil {
                Label(L("Deletes data"), systemImage: "trash").font(.caption).foregroundStyle(.secondary)
            }
            if item.mayBeRename {
                Label(L("This may be a rename. Answer it under Differences."), systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let obstacle {
                Text(SchemaScriptText.reason(obstacle, in: model.builder))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: The statements

    private var script: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                WrappingBar(spacing: BerryTheme.Space.sm, startsAtLeading: true) {
                    Picker(L("Direction"), selection: $model.showsWayBack) {
                        Text(L("Changes")).tag(false)
                        Text(L("Way Back")).tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    if let gentler = model.gentler, model.script?.hasGentlerForm == true || model.isGentle {
                        Toggle(SchemaReviewText.label(of: gentler), isOn: $model.isGentle)
                            .help(SchemaReviewText.explanation(of: gentler))
                    }
                    if model.phase == .reading || model.phase == .writing || model.isChecking {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(model.phase == .writing ? L("Writing the script") : L("Reading the target"))
                    }
                }
                ForEach(model.remarks, id: \.self) { remark in
                    Text(remark).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(BerryTheme.Space.sm)
            Divider()
            statements.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private var statements: some View {
        if case let .failed(reason) = model.phase {
            ContentUnavailableView {
                Label(L("The script could not be written"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason).textSelection(.enabled)
            } actions: {
                Button(L("Try Again")) { model.write() }
            }
            .scrollsWhereLow()
        } else if model.rows.isEmpty {
            if model.phase == .done { nothing }
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.rows) { row in
                            statement(row).id(row.id)
                            Divider()
                        }
                    }
                }
                .background(Color(NSColor.textBackgroundColor))
                .onChange(of: marked) { _, id in
                    let first = model.rows.first { row in row.reasons.contains { $0.id == id } }
                    if let first { scroll.scrollTo(first.id, anchor: .top) }
                }
            }
        }
    }

    private var nothing: some View {
        let isChosen = !model.chosen.isEmpty
        return ContentUnavailableView(
            isChosen ? L("There are no statements") : L("Nothing is selected"), systemImage: "doc.plaintext",
            description: Text(
                isChosen ? L("BerryDB has none for what is selected. The reasons are beside the differences.")
                    : L("Select a difference to get the statements for it.")
            )
        )
        .scrollsWhereLow()
    }

    private func statement(_ row: SchemaScriptModel.Row) -> some View {
        let isMarked = row.reasons.contains { $0.id == marked }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(row.reasons) { reason in
                Button(reason.text) { marked = reason.id }
                    .buttonStyle(.link).font(.caption)
                    .help(L("Shows the difference this statement is for"))
                    .padding(.leading, 50).padding(.top, BerryTheme.Space.xs)
            }
            ReviewedStatementRow(
                number: row.number, total: model.rows.compactMap(\.number).last ?? 0, sql: row.sql, note: nil, costs: row.notes, open: { _ in }
            )
        }
        .background(isMarked ? Color.accentColor.opacity(0.12) : Color.clear)
    }

    // MARK: Taking it along

    private var footer: some View {
        WrappingBar(spacing: BerryTheme.Space.sm, startsAtLeading: true) {
            Button(L("Copy SQL")) { Task { await model.copy() } }
            if model.canOpen {
                Button(L("Open in Editor")) { Task { await model.open() } }
            }
            Button(L("Save as SQL File…")) { Task { await model.save() } }
            Button(L("Save as Migration…")) { Task { await model.saveMigration() } }
                .help(L("Writes two files with the time in their names: V… for the changes and U… for the way back."))
                .disabled(model.migrationReason != nil)
            if let reason = model.migrationReason ?? model.migrationRemark {
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text(L("BerryDB only writes this script and does not run it.")).font(.caption).foregroundStyle(.secondary)
        }
        .disabled(!model.canTake)
    }
}
