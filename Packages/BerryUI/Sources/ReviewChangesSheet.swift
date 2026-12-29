import AppKit
import BerryCore
import BerryDriverKit
import SwiftUI

/// The SQL of staged grid edits or of a designer's changes, shown before any
/// of it runs, with where it will run and what it takes to confirm it.
struct ReviewChangesSheet: View {
    @Bindable var model: ReviewChangesSheetModel
    /// Off over another sheet, which would keep the settings from opening.
    var linksToSettings = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            statementList
            Divider()
            footer
        }
        .connectionWaitBanner(model.session)
        .frame(width: 720, height: 520)
        .interactiveDismissDisabled(model.isCommitting)
        .task(id: model.isOnline) { await model.details?.load() }
        .onDisappear { model.details?.stop() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(databaseText: model.title).font(.headline)
                if let label = model.session.protection.label { EnvironmentBadge(label: label) }
                Spacer()
                if let summary = model.summary {
                    Text(verbatim: summary).font(.callout)
                }
            }
            Text(databaseText: AlertWritePrompter.location(of: model.target))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let explanation = model.explanation {
                Text(databaseText: explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let reach = model.details?.reach {
                Text(verbatim: SchemaReviewText.summary(of: reach)).font(.caption)
            }
            if let choice = model.onlineChoice { onlineOption(choice.change) }
            if !model.warnings.isEmpty { warnings }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private func onlineOption(_ change: OnlineSchemaChange) -> some View {
        let explanation = SchemaReviewText.explanation(of: change)
        return VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: Binding(get: { model.isOnline }, set: { model.setOnline($0) })) {
                Text(verbatim: SchemaReviewText.label(of: change))
            }
            .toggleStyle(.checkbox)
            .disabled(model.isCommitting || model.isPartlyApplied)
            .accessibilityHint(Text(verbatim: explanation))
            Text(verbatim: explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
                .accessibilityHidden(true)
        }
    }

    /// Removed columns can bring a dozen of them, which would leave the
    /// statements no room, so they scroll from a few on, and earlier beside an
    /// error. Half a line at the end shows that there are more.
    private var warnings: some View {
        CappedScrollView(limit: model.error == nil ? 120 : 52) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.warnings, id: \.self) { warning in
                    AccessNote(text: warning, symbol: "exclamationmark.triangle", color: .orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Warnings"))
    }

    private var statementList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !model.leftOut.isEmpty {
                    RowsLeftOutList(rows: model.leftOut)
                    Divider()
                }
                ForEach(model.statements.indices, id: \.self) { index in
                    ReviewedStatementRow(
                        number: SchemaReviewText.number(of: index, in: model.statements), total: SchemaReviewText.count(model.statements), sql: model.statements[index].sql,
                        note: model.notes[index], costs: model.details?.notes(at: index) ?? [], open: { model.details?.open($0) }
                    )
                    Divider()
                }
                if let details = model.details { SchemaReviewSection(details: details) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(NSColor.textBackgroundColor))
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            WriteQuestionView(
                level: model.level, protection: model.session.protection, sessionID: model.session.id,
                isRunning: model.isCommitting, typedName: $model.typedName, linksToSettings: linksToSettings
            )
            if let error = model.error {
                // The end of a long message names what was not applied.
                CappedScrollView(limit: 100) { errorText(error) }
            }
            if let error = model.fileError { errorText(error) }
            if model.isPartlyApplied {
                Text(databaseText: model.partialNote ?? SchemaReviewText.cannotRunAgain())
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button(L("Copy SQL")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.script, forType: .string)
                }
                .accessibilityHint(L("Copies every statement shown here."))
                if let details = model.details, details.canCheck {
                    Button(L("Check the Data")) { details.check() }
                        .disabled(details.isChecking || model.isCommitting)
                        .help(L("Looks for rows that would make a statement fail. It only reads, on a connection of its own."))
                        .accessibilityHint(L("Looks for rows that would make a statement fail. It only reads, on a connection of its own."))
                    if details.isChecking { ProgressView().controlSize(.small).accessibilityHidden(true) }
                }
                if model.fileName != nil {
                    Button(L("Save as SQL File…")) { model.save() }
                        .accessibilityHint(L("Writes every statement shown here to a file and runs nothing."))
                        .disabled(model.isCommitting)
                }
                Spacer()
                if let progress = model.progress {
                    Text(BufferStatusBar.pendingText(count: progress.total, progress: progress))
                        .foregroundStyle(.secondary)
                }
                if let step = model.stepText {
                    Text(verbatim: step).foregroundStyle(.secondary).monospacedDigit()
                }
                if model.canStop {
                    Button(L("Stop")) { model.stop() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.isStopping)
                        .help(Text(verbatim: SchemaReviewText.stopping(model.statements)))
                        .accessibilityHint(Text(verbatim: SchemaReviewText.stopping(model.statements)))
                } else {
                    Button(model.isPartlyApplied ? L("Close") : L("Cancel")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(model.isCommitting)
                        .accessibilityHint(model.isPartlyApplied ? L("Runs nothing more.") : model.cancelHint)
                }
                Button { model.commit() } label: {
                    if model.isCommitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L("Commit"))
                    }
                }
                .keyboardShortcut(ShortcutStore.shared.keyboardShortcut(for: .saveSQL))
                .buttonStyle(.borderedProminent)
                .disabled(!model.canCommit)
                .help(Text(verbatim: L("Commit") + "  " + ShortcutStore.shared.shortcut(for: .saveSQL).display))
                .accessibilityLabel(L("Commit"))
                .accessibilityHint(L("Runs the statements shown here."))
            }
        }
        .padding(12)
    }

    private func errorText(_ error: String) -> some View {
        Label { Text(databaseText: error) } icon: { Image(systemName: "xmark.octagon.fill") }
            .foregroundStyle(.red)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// As tall as its content up to `limit`, where it starts to scroll, so that
/// long texts leave the rest of a window its room. With `least` it gives way
/// down to that height where the parts around it need the room.
struct CappedScrollView<Content: View>: View {
    private let limit: CGFloat
    private let least: CGFloat
    private let content: Content
    @State private var contentHeight: CGFloat = 20

    init(limit: CGFloat, least: CGFloat = .infinity, @ViewBuilder content: () -> Content) {
        self.limit = limit
        self.least = least
        self.content = content()
    }

    var body: some View {
        ScrollView {
            content
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .frame(minHeight: min(contentHeight, limit, least), maxHeight: min(contentHeight, limit))
        .scrollIndicatorsFlash(onAppear: true)
    }
}

/// The question of the gate in the sheet that shows what will run, with the
/// name to type where a click is not enough. Nothing when it asks nothing.
struct WriteQuestionView: View {
    let level: DangerLevel
    let protection: ConnectionProtection
    let sessionID: UUID
    let isRunning: Bool
    @Binding var typedName: String
    /// Whether the sheet can be left for the settings of the connection
    /// without losing what was edited in it.
    var linksToSettings = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let question = level.question {
            AccessNote(text: question, symbol: "exclamationmark.triangle.fill", color: protection.isProduction ? .red : .orange, font: .body)
            HStack(spacing: 4) {
                Text(AlertWritePrompter.levelText(of: protection)).foregroundStyle(.secondary)
                if linksToSettings, let openSettings = WorkspaceViewModel.protectionEditor(ofSession: sessionID) {
                    Button(L("Connection Settings…")) {
                        dismiss()
                        openSettings()
                    }
                    .buttonStyle(.link)
                    .disabled(isRunning)
                    .help(L("Runs nothing and opens the settings of this connection."))
                }
            }
            .font(.caption)
        }
        if let name = level.expectedName {
            HStack {
                Text(databaseText: L("Type “\(name)” to confirm."))
                TextField(name, text: $typedName)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                    .disabled(isRunning)
                    .accessibilityLabel(L("Type “\(name)” to confirm."))
            }
        }
    }
}

/// One statement, numbered unless it is a setting for the ones after it.
struct ReviewedStatementRow: View {
    let number: Int?
    let total: Int
    let sql: String
    let note: String?
    let costs: [SchemaNote]
    let open: (String) -> Void
    @State private var showsAll = false

    var body: some View {
        let shown = ReviewedStatementText(sql, showsAll: showsAll)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: number.map { "\($0)" } ?? "")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(minWidth: 28, alignment: .trailing)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(databaseText: shown.highlighted)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(number.map { L("Statement \($0) of \(total)") } ?? L("Setting for the next statements"))
                    .accessibilityValue(([shown.text] + costs.map(\.text)).joined(separator: "\n"))
                if let note {
                    Text(databaseText: note).font(.caption).foregroundStyle(.secondary)
                }
                SchemaStatementNotes(notes: costs, open: open)
                if shown.isShortened {
                    Button(L("Show the whole statement")) { showsAll = true }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// A statement as the sheet draws it. A cell can hold megabytes, which would
/// take seconds to lay out, so a long statement is cut and says so; Copy SQL
/// and Commit use the whole of it.
struct ReviewedStatementText {
    static let longest = 10_000

    let text: String
    let isShortened: Bool

    init(_ sql: String, showsAll: Bool) {
        isShortened = !showsAll && sql.utf16.count > Self.longest
        text = isShortened ? String(sql.prefix(Self.longest)) + "…" : sql
    }

    /// The colors of the SQL editor.
    @MainActor
    var highlighted: AttributedString {
        var result = AttributedString(text)
        guard text.utf16.count <= Self.longest + 1 else { return result }
        let storage = NSTextStorage(string: text)
        SQLSyntaxHighlighter.highlight(storage)
        storage.enumerateAttribute(
            .foregroundColor, in: NSRange(location: 0, length: storage.length)
        ) { value, range, _ in
            guard let color = value as? NSColor, let range = Range(range, in: result) else { return }
            result[range].swiftUI.foregroundColor = Color(nsColor: color)
        }
        return result
    }
}

/// Opens the review of a grid's staged edits when there is one.
private struct GridReviewSheet: ViewModifier {
    @Bindable var staging: GridEditStaging

    func body(content: Content) -> some View {
        content.sheet(item: $staging.review) { ReviewChangesSheet(model: $0) }
    }
}

extension View {
    func reviewSheet(for staging: GridEditStaging) -> some View {
        modifier(GridReviewSheet(staging: staging))
    }
}
