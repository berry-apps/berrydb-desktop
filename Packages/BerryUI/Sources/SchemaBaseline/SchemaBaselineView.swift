import BerryGraph
import BerryStore
import SwiftUI

/// The baseline of a connection: what is pinned and how the last check ended
/// on top, and below what differs, table by table.
struct SchemaBaselineView: View {
    let model: SchemaBaselineModel
    let onClose: () -> Void

    @State private var isChoosing = false
    @State private var confirmsRenewal = false
    @State private var confirmsRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding()
            if let baseline = model.baseline { status(baseline).padding(.horizontal).padding(.bottom, BerryTheme.Space.sm) }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await model.refresh() }
        .onChange(of: model.baseline?.id) { isChoosing = false }
        .alert(L("Use the present schema as the baseline?"), isPresented: $confirmsRenewal) {
            Button(L("Pin")) { model.pin(.now) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("The schema is read again and replaces the baseline. What was accepted is forgotten, since it is in the new one. Nothing changes in the database."))
        }
        .alert(L("Remove the baseline of this connection?"), isPresented: $confirmsRemoval) {
            Button(L("Remove"), role: .destructive) { Task { await model.remove() } }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("The stored copy of the schema is deleted. Nothing changes in the database."))
        }
    }

    private var header: some View {
        WrappingBar(spacing: BerryTheme.Space.sm) {
            Text(L("Schema Baseline")).font(.headline).fixedSize()
            if model.isBusy {
                Button(L("Cancel")) { model.cancel() }
            } else if model.baseline != nil {
                Button(L("Check Now")) { model.checkNow() }
            }
            if model.baseline != nil {
                Menu(L("Baseline")) {
                    Button(L("Accept All Differences")) { model.accept(model.open) }.disabled(!model.hasOpen)
                    Divider()
                    Button(L("Use the Present Schema…")) { confirmsRenewal = true }
                    Button(L("Choose Another Baseline…")) { isChoosing = true }
                    Divider()
                    Button(L("Remove Baseline…"), role: .destructive) { confirmsRemoval = true }
                }
                .fixedSize()
                .disabled(model.isBusy)
            }
            Button(L("Close")) { onClose() }
        }
    }

    private func status(_ baseline: SchemaBaseline) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(SchemaBaselineText.result(baseline.check), systemImage: SchemaBaselineText.symbol(baseline.check)).font(.callout)
            if let failure = model.decisionFailure {
                Label(L("The answer was not kept. \(failure)"), systemImage: "exclamationmark.triangle").font(.callout)
            }
            let unseen = model.unseenElsewhere
            if !unseen.isEmpty {
                WrappingBar(spacing: BerryTheme.Space.sm, startsAtLeading: true) {
                    Label(SchemaBaselineText.unseen(unseen), systemImage: "eye.slash").font(.callout)
                    Button(L("Count These Again")) { model.countAgain(unseen) }.controlSize(.small).disabled(model.isBusy)
                }
            }
            Group {
                if let check = baseline.check { Text(SchemaBaselineText.times(check)) }
                Text(SchemaBaselineText.source(baseline) + " " + SchemaBaselineText.pinned(baseline))
                Text(SchemaBaselineText.covers)
                if let manual = model.manual { Text(SchemaBaselineText.manual(manual)) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var content: some View {
        if model.phase == .pinning {
            ProgressView(L("Reading the schema to pin…"))
        } else if model.phase == .checking {
            ProgressView(L("Reading the schema…"))
        } else if !model.canPin {
            ContentUnavailableView {
                Label(L("No baseline"), systemImage: "pin.slash")
            } description: {
                Text(model.manual.map(SchemaBaselineText.manual) ?? "")
            }
            .scrollsWhereLow()
        } else if model.isUnreadable {
            ContentUnavailableView {
                Label(L("The baseline cannot be read"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(SchemaBaselineText.unreadable)
            } actions: {
                Button(L("Remove Baseline…"), role: .destructive) { confirmsRemoval = true }
            }
            .scrollsWhereLow()
        } else if model.isLoaded, model.baseline == nil || isChoosing {
            SchemaBaselineChooser(model: model, isChoosing: $isChoosing)
        } else {
            differences
        }
    }

    private var differences: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let reason = model.failure { SchemaBaselineFailure(reason: reason).padding() }
            if let compare = model.compare {
                SchemaCompareView(model: compare, onClose: onClose, baseline: model)
            } else if model.isLoaded {
                ContentUnavailableView {
                    Label(L("The differences are not listed"), systemImage: "arrow.clockwise")
                } description: {
                    Text(L("The schema of this connection is not kept on this Mac. Check Now reads it and lists what differs."))
                } actions: {
                    Button(L("Check Now")) { model.checkNow() }
                }
                .scrollsWhereLow()
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct SchemaBaselineFailure: View {
    let reason: String

    var body: some View {
        Label(reason, systemImage: "exclamationmark.triangle")
            .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

/// Chooses which schema is pinned.
private struct SchemaBaselineChooser: View {
    let model: SchemaBaselineModel
    @Binding var isChoosing: Bool

    private enum Kind: Hashable { case now, date, file, connection }

    @State private var kind = Kind.now
    @State private var date = Date()
    @State private var file: SchemaSideFile?
    @State private var fileFailure: String?
    @State private var other: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
                Text(L("Pin the schema this connection should have. BerryDB keeps a copy of it on this Mac and says when the connection differs from it."))
                if model.baseline == nil, let manual = model.manual { Text(SchemaBaselineText.manual(manual)).foregroundStyle(.secondary) }
                Picker(L("Baseline"), selection: $kind) {
                    Text(L("The present schema")).tag(Kind.now)
                    Text(L("A date in the history")).tag(Kind.date)
                    Text(L("A schema file")).tag(Kind.file)
                    Text(L("Another connection, as it is now")).tag(Kind.connection)
                }
                .pickerStyle(.radioGroup)
                details
                if let reason = model.failure { SchemaBaselineFailure(reason: reason) }
                HStack {
                    if model.baseline != nil { Button(L("Cancel")) { isChoosing = false } }
                    Button(L("Pin as Baseline")) { if let origin { model.pin(origin) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(origin == nil)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 460, alignment: .leading)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            await model.loadSpan()
            if let span = model.span { date = span.to }
        }
    }

    @ViewBuilder private var details: some View {
        switch kind {
        case .now: EmptyView()
        case .date:
            if let span = model.span {
                DatePicker(L("Date"), selection: $date, displayedComponents: [.date, .hourAndMinute])
                caption(SchemaCompareText.span(span))
            } else {
                caption(L("Nothing is recorded for this connection yet."))
            }
        case .file:
            if let file { caption(file.name + "\n" + SchemaCompareText.file(file.snapshot)) }
            if let fileFailure { SchemaBaselineFailure(reason: fileFailure) }
            Button(file == nil ? L("Choose a File…") : L("Choose Another File…")) { openFile() }
        case .connection:
            let others = model.others
            if others.isEmpty {
                caption(L("There is no other connection of the same engine."))
            } else {
                Picker(L("Connection"), selection: $other) {
                    Text(L("Choose a connection")).tag(UUID?.none)
                    ForEach(others) { profile in Text(SchemaCompareText.label(of: profile, among: others)).tag(UUID?.some(profile.id)) }
                }
                caption(L("Its schema is copied once. The baseline does not follow it."))
            }
        }
    }

    private var origin: SchemaBaselineModel.Origin? {
        switch kind {
        case .now: .now
        case .date: model.span == nil ? nil : .recorded(at: date)
        case .file: file.map { .file($0) }
        case .connection: other.map { .connection($0) }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func openFile() {
        Task {
            guard let url = await SchemaFilePanel.chooseFile() else { return }
            do {
                file = try await SchemaSideFile.open(url)
                fileFailure = nil
            } catch {
                fileFailure = SchemaCompareText.reason(error)
            }
        }
    }
}

/// Accepts the difference of one table or view, or takes that back.
struct SchemaBaselineDecision: View {
    let model: SchemaBaselineModel
    let entry: SchemaComparison.Entry

    var body: some View {
        let isUnseen = model.isUnseen(entry.id)
        if entry.isDifference || isUnseen {
            HStack(spacing: BerryTheme.Space.sm) {
                if model.isAccepted(entry.id) {
                    Label(L("Accepted as intended. It counts again when this object changes."), systemImage: "checkmark.seal")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Button(L("Count It Again")) { model.countAgain([entry.id]) }
                } else {
                    if model.mayBeHidden(entry) {
                        Label(SchemaBaselineText.notChecked(isAccepted: isUnseen, isGone: entry.target == nil), systemImage: "eye.slash")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    if isUnseen { Button(L("Count It Again")) { model.countAgain([entry.id]) } }
                    if entry.isDifference {
                        Button(L("Accept as Intended")) { model.accept([entry]) }
                            .help(L("Leaves this difference out of the count until the object changes once more"))
                    }
                }
            }
            .disabled(model.isBusy)
        }
    }
}

/// How many tables and views differ from the baseline, or that the last check
/// did not finish. Nothing while the schema matches.
struct SchemaBaselineBadge: View {
    /// Nil for a baseline that cannot be read.
    let check: SchemaBaseline.Check?
    let open: () -> Void

    static func isShown(_ check: SchemaBaseline.Check?) -> Bool {
        guard let check else { return false }
        return check.counted > 0 || check.problem != nil
    }

    var body: some View {
        let text = SchemaBaselineText.badge(check)
        let counted = check?.counted ?? 0
        Button(action: open) {
            HStack(spacing: 2) {
                if check == nil || check?.problem != nil { Image(systemName: "exclamationmark.triangle.fill") }
                if counted > 0 { Text(verbatim: "\(counted)").monospacedDigit() }
            }
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.quaternary, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(text)
        .accessibilityLabel(text)
        .accessibilityHint(L("Opens the comparison with the baseline"))
    }
}
