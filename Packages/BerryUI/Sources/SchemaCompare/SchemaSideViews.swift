import BerryGraph
import SwiftUI

/// Whether a side is the database now, its recorded state of a date, a named
/// point or a file.
struct SchemaSideOriginView: View {
    let model: SchemaCompareModel
    let side: SchemaComparison.Side

    /// The named points of the chosen connection, while they are open.
    @State private var managed: SchemaPointsModel?

    private enum Kind: Hashable { case now, date, point, file }

    private var choice: SchemaCompareModel.Choice { model.choice(side) }
    private var title: String { side == .source ? L("Source") : L("Target") }

    private var kind: Kind {
        switch choice.origin {
        case .now: .now
        case .recorded: .date
        case .point: .point
        case .file: .file
        }
    }

    /// Those of the connection, with the chosen one also after it was deleted.
    private var points: [SchemaPoint] {
        let known = choice.profileID.flatMap { model.sources.points[$0] } ?? []
        guard let chosen = choice.origin.point, !known.contains(where: { $0.id == chosen.id }) else { return known }
        return [chosen] + known
    }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            Picker(L("As of"), selection: Binding(get: { kind }, set: { choose($0) })) {
                Text(L("Now")).tag(Kind.now)
                Text(L("A date in the history")).tag(Kind.date)
                if !points.isEmpty { Text(L("A named point")).tag(Kind.point) }
                Text(L("A schema file")).tag(Kind.file)
            }
            .accessibilityLabel(L("Time of \(title)"))
            details
            if let failure = model.sources.fileFailures[side] {
                Label(failure, systemImage: "exclamationmark.triangle").font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: choice.profileID) {
            await model.sources.loadSpan(of: choice.profileID)
            await model.loadPoints(of: choice.profileID)
        }
        .schemaPointsSheet(managed) { Task { await model.loadPoints(of: choice.profileID) } }
    }

    @ViewBuilder private var details: some View {
        switch choice.origin {
        case .now: EmptyView()
        case let .recorded(date): recorded(date)
        case let .point(point):
            Picker(L("Named point"), selection: Binding(get: { point.id }, set: { choosePoint($0) })) {
                ForEach(points) { Text(SchemaPointText.title($0)).tag($0.id) }
            }
            .accessibilityLabel(L("Named point of \(title)"))
            ForEach(SchemaPointText.coverage(point), id: \.self) { caption($0) }
            Button(L("Named Points…")) { manage(point.profileID) }
                .help(L("Rename or delete the named points of this connection. It need not be open."))
                .accessibilityLabel(L("Named points of \(title)"))
        case let .file(file):
            caption(SchemaCompareText.file(file.snapshot))
            Button(L("Choose Another File…")) { openFile() }
        }
    }

    @ViewBuilder private func recorded(_ date: Date) -> some View {
        DatePicker(
            L("Date"), selection: Binding(get: { date }, set: { model.setDate($0, for: side) }),
            displayedComponents: [.date, .hourAndMinute]
        )
        .accessibilityLabel(L("Date of \(title)"))
        if let id = choice.profileID, let known = model.sources.spans[id] {
            if let span = known {
                caption(SchemaCompareText.span(span))
                if date < span.from {
                    Button(L("Use the Earliest Date")) { model.setDate(span.from, for: side) }
                }
            } else {
                caption(L("Nothing is recorded for this connection yet."))
            }
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func choose(_ kind: Kind) {
        switch kind {
        case .now: model.setDate(nil, for: side)
        case .date: model.setDate(firstDate, for: side)
        case .point: choosePoint(points.first?.id)
        case .file: openFile()
        }
    }

    private func choosePoint(_ id: UUID?) {
        guard let point = points.first(where: { $0.id == id }) else { return }
        model.setPoint(point, for: side)
    }

    private func manage(_ profileID: UUID) {
        let opened = SchemaPointsModel(work: model.sources.pointsWork(profileID))
        opened.show(.list)
        managed = opened
    }

    /// A day before the last check, or the first date there is.
    private var firstDate: Date {
        let known = choice.profileID.flatMap { model.sources.spans[$0] ?? nil }
        guard let span = known else { return Date() }
        return max(span.from, span.to.addingTimeInterval(-86_400))
    }

    private func openFile() {
        Task {
            guard let url = await SchemaFilePanel.chooseFile() else { return }
            await model.open(url, as: side)
        }
    }
}

/// Saves the present schema of a side as a file, after saying what is in it.
struct SchemaFileMenu: View {
    let model: SchemaCompareModel

    private var saver: SchemaFileSaver { model.sources.saver }

    var body: some View {
        Menu(L("Save as File")) {
            item(L("Schema of the Source…"), model.source)
            item(L("Schema of the Target…"), model.target)
            if model.source.origin != .now || model.target.origin != .now {
                Text(L("Only the present schema of a connection can be saved."))
            }
        }
        .fixedSize()
        .disabled(saver.phase == .reading)
        .alert(
            L("Save the schema of “\(saver.asked?.name ?? "")” as a file?"), isPresented: Binding(
                get: { saver.asked != nil }, set: { if !$0 { saver.dismiss() } }
            ), presenting: saver.asked
        ) { side in
            Button(L("Choose Where to Save…")) { saver.save(side) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { side in
            Text(SchemaCompareText.fileContents(side.profile?.driver))
        }
        .alert(
            L("Mask default values that can hold a password?"), isPresented: Binding(
                get: { saver.found != nil }, set: { if !$0 { saver.dismissFound() } }
            ), presenting: saver.found
        ) { found in
            Button(L("Mask Values")) { saver.save(found, masksDefaults: true) }
            Button(L("Keep Values")) { saver.save(found, masksDefaults: false) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { found in
            Text(SchemaCompareText.defaultsInFile(found.columns))
        }
    }

    private func item(_ title: String, _ choice: SchemaCompareModel.Choice) -> some View {
        let side = model.side(of: choice)
        return Button(title) { if let side { saver.ask(side) } }.disabled(side?.writable == nil)
    }
}

/// How the saving of a file goes.
struct SchemaFileStatus: View {
    let saver: SchemaFileSaver

    var body: some View {
        if saver.phase != .idle {
            HStack(spacing: BerryTheme.Space.sm) {
                switch saver.phase {
                case .idle: EmptyView()
                case .reading:
                    ProgressView().controlSize(.small)
                    text(L("Reading the schema for the file…"))
                    Button(L("Cancel")) { saver.cancel() }
                case .asking:
                    text(L("The file is not saved yet."))
                    Button(L("Cancel")) { saver.dismissFound() }
                case let .saved(name, unread):
                    Label { text(Self.saved(name, unread)) } icon: { Image(systemName: "checkmark.circle").accessibilityHidden(true) }
                    done
                case let .failed(reason):
                    Label { text(reason) } icon: { Image(systemName: "exclamationmark.triangle").accessibilityHidden(true) }
                    done
                }
            }
            .padding(.horizontal).padding(.bottom, BerryTheme.Space.sm)
        }
    }

    private static func saved(_ name: String, _ unread: Int) -> String {
        if unread == 0 { return L("Saved “\(name)”.") }
        return L("Saved “\(name)”. Tables and views that could not be read, and are marked so in it: \(unread).")
    }

    private var done: some View { Button(L("OK")) { saver.clear() } }

    private func text(_ text: String) -> some View {
        Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}

/// The facts of one table that a past state or a file does not hold.
struct SchemaUnrecordedFacts: View {
    let entry: SchemaComparison.Entry
    let outcome: SchemaCompareModel.Outcome

    var body: some View {
        if !entry.unrecorded.isEmpty {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Label(L("Not recorded"), systemImage: "clock.badge.questionmark").font(.callout.weight(.semibold))
                ForEach(entry.unrecorded, id: \.self) { gap in
                    Text(SchemaCompareText.unrecorded(gap, of: entry.object(gap.side), in: outcome.name(gap.side)))
                        .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
