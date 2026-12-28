import BerryGraph
import SwiftUI

/// The named points of a connection, and the form for the name and the note of
/// one.
struct SchemaPointsSheet: View {
    @Bindable var model: SchemaPointsModel
    /// What it opened with, which stays while it closes.
    let screen: SchemaPointsModel.Screen

    @State private var doomed: SchemaPoint?
    @FocusState private var isNameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.md) {
            switch model.screen ?? screen {
            case .list: list
            case let .new(version): form(L("Name a Version of the Schema"), SchemaPointText.version(version))
            case let .edit(point): form(L("Edit Named Point"), SchemaCompareText.text(point.takenAt))
            }
        }
        .padding()
        .frame(width: 520)
        // Another window can have changed them.
        .task { await model.load() }
    }

    // MARK: List

    @ViewBuilder private var list: some View {
        Text(L("Named Points")).font(.headline)
        if let failure = model.failure { problem(failure) }
        let refusal = model.work.refusal()
        if model.points.isEmpty {
            // Otherwise it is not known that there are none.
            if model.failure == nil, refusal == nil { empty }
        } else {
            ScrollView {
                LazyVStack(spacing: BerryTheme.Space.sm) {
                    ForEach(model.points) { row($0) }
                }
            }
            .frame(height: 360)
            caption(SchemaPointText.storage(model.points))
        }
        if let refusal { caption(refusal) }
        HStack {
            if let draft = model.draft {
                Button(L("Continue Naming…")) { model.show(.new(draft.version)) }
            } else {
                Button(L("Name the Present Schema…")) { model.show(.new(.present)) }.disabled(refusal != nil)
            }
            Spacer()
            Button(L("Close")) { model.close() }.keyboardShortcut(.cancelAction)
        }
        .alert(
            L("Delete the named point “\(doomed?.name ?? "")”?"),
            isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed
        ) { point in
            Button(L("Delete"), role: .destructive) { Task { await model.delete(point) } }
            Button(L("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(L("The stored copy of the schema is deleted. This cannot be undone. Nothing changes in the database."))
        }
    }

    private var empty: some View {
        ContentUnavailableView(
            L("No named points yet"), systemImage: "bookmark",
            description: Text(L("Name the present schema or an earlier version to compare with it later. It is kept until you delete it, also when old changes are cleaned up."))
        )
    }

    private func row(_ point: SchemaPoint) -> some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
                Text(point.name).font(.callout.weight(.semibold)).textSelection(.enabled)
                caption(SchemaPointText.dateAndSize(point))
                if !point.note.isEmpty { Text(point.note).font(.callout).textSelection(.enabled) }
                ForEach(SchemaPointText.coverage(point), id: \.self) { caption($0) }
                if let other = SchemaPointText.otherDatabase(point, now: model.work.database()) {
                    Label(other, systemImage: "exclamationmark.triangle").font(.caption)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            WrappingBar(spacing: BerryTheme.Space.sm, startsAtLeading: true) {
                Button(L("Compare with the Present Schema")) { model.compare(point, with: nil) }
                    .accessibilityLabel(L("Compare the named point “\(point.name)” with the present schema"))
                let others = model.points.filter { $0.id != point.id }
                if !others.isEmpty {
                    Menu(L("Compare with")) {
                        ForEach(others) { other in Button(SchemaPointText.title(other)) { model.compare(point, with: other) } }
                    }
                    .fixedSize()
                    .accessibilityLabel(L("Compare the named point “\(point.name)” with another one"))
                }
                HStack(spacing: BerryTheme.Space.sm) {
                    Button(L("Edit…")) { model.show(.edit(point)) }.accessibilityLabel(L("Edit the named point “\(point.name)”"))
                    Button(L("Delete…")) { doomed = point }.accessibilityLabel(L("Delete the named point “\(point.name)”"))
                }
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bentoCard()
    }

    // MARK: Form

    @ViewBuilder private func form(_ title: String, _ explanation: String) -> some View {
        Text(title).font(.headline)
        caption(explanation)
        Group {
            TextField(L("Name"), text: $model.name).focused($isNameFocused)
            TextField(L("Note (optional)"), text: $model.note, axis: .vertical).lineLimit(2...5)
        }
        .textFieldStyle(.roundedBorder)
        .disabled(model.isSaving)
        .onAppear { isNameFocused = true }
        if let failure = model.savingFailure { problem(failure) }
        HStack {
            if model.isSaving {
                ProgressView().controlSize(.small)
                caption(L("Saving the schema…"))
            } else if model.savingFailure != nil, case .new? = model.screen {
                Button(L("Show Named Points…")) { model.show(.list) }
            }
            Spacer()
            Button(L("Cancel")) { model.back() }.keyboardShortcut(.cancelAction)
            Button(L("Save")) { model.save() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!model.canSave)
        }
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.callout).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// Shows what `model` has open of the named points.
    func schemaPointsSheet(_ model: SchemaPointsModel?, onDismiss: (() -> Void)? = nil) -> some View {
        // Read here, so that the view around it follows the model.
        let screen = model?.screen
        return sheet(item: Binding(get: { screen }, set: { if $0 == nil { model?.close() } }), onDismiss: onDismiss) { screen in
            if let model { SchemaPointsSheet(model: model, screen: screen) }
        }
    }
}

/// Opens the named points from the schema history, or names the present
/// schema.
struct SchemaPointsMenu: View {
    let model: SchemaPointsModel

    var body: some View {
        let refusal = model.work.refusal()
        Menu(L("Named Points")) {
            Button(L("Name the Present Schema…")) { model.show(.new(.present)) }.disabled(refusal != nil)
            if let refusal { Text(refusal) }
            Button(L("Show Named Points…")) { model.show(.list) }
        }
        .fixedSize()
    }
}

/// The names of the points that have the version of one change.
struct SchemaPointNames: View {
    let points: [SchemaPoint]

    var body: some View {
        ForEach(points) { point in
            Label(point.name, systemImage: "bookmark").font(.caption).lineLimit(2)
                .accessibilityLabel(L("Named point “\(point.name)”"))
        }
    }
}
