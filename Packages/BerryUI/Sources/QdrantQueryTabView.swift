import BerryDataSourceKit
import SwiftUI

/// One Qdrant query tab: a hybrid Form/JSON editor on top, the
/// result grid below — the vector sibling of `MongoShellTabView`. Reads stream
/// into the grid; writes (upsert/delete points) go through `onApplyWrites` so the
/// danger-gate/confirm is never bypassed.
struct QdrantQueryTabView: View {
    @Bindable var state: QdrantQueryTabState
    let session: DataSourceSession?
    let collections: [String]
    let onApplyWrites: ([DataSourceChangeSet]) async -> DataSourceBatchOutcome
    var onRefreshSchema: (() -> Void)? = nil
    var onSave: (() -> Void)? = nil
    var onFindSimilar: ((PointID, VectorField, String) -> Void)? = nil

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            VSplitView {
                editor
                    .frame(minHeight: 80, maxHeight: .infinity)
                resultsPane
                    .frame(minHeight: 80, maxHeight: .infinity)
            }
        }
        .task(id: VectorsNeeded(collection: state.editedCollection, session: session?.id)) { await readVectors() }
    }

    private struct VectorsNeeded: Equatable {
        let collection: String
        let session: UUID?
    }

    /// Runs again while the name of the collection is typed, so it waits
    /// until the user pauses.
    private func readVectors() async {
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled else { return }
        await state.readVectorFields(on: session)
    }

    // MARK: - Toolbar

    private var toolbar: some View {
        QueryTabToolbar(
            canRun: session != nil && !state.isRunning,
            isRunning: state.isRunning,
            onRun: run,
            onStop: { state.cancel() },
            leading: {
                if let onSave {
                    Button(action: onSave) {
                        Label(L("Save"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
                    .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
                    .iconName(L("Save query"))
                }
            },
            trailing: {
                Picker("", selection: $state.mode) {
                    Text(L("Form")).tag(QdrantQueryTabState.Mode.form)
                    Text(L("JSON")).tag(QdrantQueryTabState.Mode.json)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .onChange(of: state.mode) { old, new in
                    if old == .form, new == .json { state.syncFormToJSON() }
                    if old == .json, new == .form { state.syncJSONToForm() }
                }
            }
        )
    }

    // MARK: - Editor (Form or JSON)

    @ViewBuilder
    private var editor: some View {
        switch state.mode {
        case .form: form
        case .json: jsonEditor
        }
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                labeled(L("Collection")) {
                    if collections.isEmpty {
                        TextField(L("Collection name"), text: collection)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        Picker("", selection: collection) {
                            Text(L("Select a collection")).tag("")
                            ForEach(collections, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                    }
                }
                if !state.vectorFields.isEmpty || state.vectorName != nil {
                    labeled(L("Vector to search by")) { vectorPicker }
                }
                labeled(L("Compare with")) {
                    Picker(L("Compare with"), selection: $state.comparesWithPoint) {
                        Text(L("A vector")).tag(false)
                        Text(L("The vector of a point")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    if state.comparesWithPoint {
                        TextField(L("Id of the point: a whole number or a UUID"), text: $state.pointText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.callout, design: .monospaced))
                    } else {
                        TextField(vectorHint, text: $state.vectorText, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...4)
                            .font(.system(.callout, design: .monospaced))
                    }
                }
                HStack(spacing: 16) {
                    labeled(L("Top K")) {
                        TextField("", value: $state.topK, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)
                    }
                    labeled(isNearestSmallest ? L("Distance ≤") : L("Score ≥")) {
                        TextField(L("optional"), text: $state.scoreThresholdText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 100)
                    }
                    Spacer()
                }
                labeled(L("Payload filter")) {
                    TextField(filterHint, text: $state.payloadFilterText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...5)
                        .font(.system(.callout, design: .monospaced))
                }
                Toggle(L("Load the vectors of the points"), isOn: $state.loadsVectors)
                    .toggleStyle(.checkbox)
                Text(L("Switch to JSON for upsert/delete (write) queries."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(12)
        }
    }

    private var collection: Binding<String> {
        Binding(get: { state.collection }, set: { state.choose(collection: $0) })
    }

    private var vectorPicker: some View {
        Picker(L("Vector to search by"), selection: $state.vectorName) {
            if state.vectorField == nil {
                Text(state.vectorName ?? L("Select a vector")).tag(state.vectorName)
            }
            ForEach(state.vectorFields, id: \.self) { field in
                Text(field.summary).tag(field.name)
            }
        }
        .labelsHidden()
    }

    private var isNearestSmallest: Bool { state.vectorField?.isNearestSmallest == true }

    private var vectorHint: String {
        let example = switch state.vectorField?.kind {
        case .sparse?: "{\"indices\": [1, 5], \"values\": [0.3, 0.8]}"
        case .multi?: "[[0.1, 0.2], [0.3, 0.4]]"
        case .dense?, nil: "[0.1, 0.2, …]"
        }
        return L("\(example) — empty browses all points")
    }

    /// The form that Qdrant takes
    /// (https://qdrant.tech/documentation/concepts/filtering/).
    private var filterHint: String {
        let example = "{\"must\": [{\"key\": \"lang\", \"match\": {\"value\": \"vi\"}}]}"
        return L("\(example) — optional")
    }

    private var jsonEditor: some View {
        MongoShellTextView(
            text: $state.rawJSON,
            documentID: state.id,
            onCursorMove: { _ in },
            onRun: run,
            completionItems: { text, cursor in
                QdrantCompletionProvider.suggestions(text: text, utf16Cursor: cursor, collections: collections, vectors: state.vectorFields)
            },
            pendingFocus: state.pendingFocus,
            onDidFocus: { state.pendingFocus = false },
            pendingEdit: $state.pendingEdit
        )
    }

    private func labeled(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }

    // MARK: - Results

    @ViewBuilder
    private var resultsPane: some View {
        if let failure = state.failure {
            QueryErrorView(failure: failure, query: session?.failedQuery(
                id: state.runID, in: state, statement: state.ranText, failure: failure,
                collections: collections
            ))
        } else {
            VStack(spacing: 0) {
                points
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                DataSourceStatusBar(buffer: state.buffer, writeError: state.copyError, isRunning: state.isRunning)
            }
        }
    }

    private var points: DocumentGridView {
        var grid = DocumentGridView(buffer: state.buffer)
        grid.showsPoints = true
        guard let session, let onFindSimilar, !state.resultFields.isEmpty else { return grid }
        let collection = state.resultCollection
        grid.points = PointGrid(
            fields: state.resultFields,
            onFindSimilar: { id, field in onFindSimilar(id, field, collection) },
            onCopyVector: { document, field in Task { await state.copyVector(field, of: document, on: session) } },
            loadingControl: state.mode == .json ? "with_vector" : L("Load the vectors of the points")
        )
        return grid
    }

    private func run() {
        guard let session else { return }
        state.run(session: session, applyWrites: onApplyWrites, onComplete: onRefreshSchema)
    }
}

extension VectorField {
    /// E.g. "title · dense · 768 · Cosine".
    var summary: String {
        let kindName = switch kind {
        case .dense: L("dense")
        case .sparse: L("sparse")
        case .multi: L("several lists")
        }
        let parts: [String?] = [name ?? L("no name"), kindName, size.map { String($0) }, distance, datatype]
        return parts.compactMap { $0 }.joined(separator: " · ")
    }
}
