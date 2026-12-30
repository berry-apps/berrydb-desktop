import BerryCore
import BerryDriverKit
import BerryStore
import SwiftUI

/// Every plan kept with Save for Replay, in a window of its own: it needs no
/// connection.
public struct SavedPlansView: View {
    /// The `id` of the window's scene, for `openWindow(id:)`.
    public static let windowID = "saved-plans"

    @State private var model: SavedPlansModel

    public init() { self.init(model: SavedPlansModel()) }

    init(model: SavedPlansModel) { _model = State(initialValue: model) }

    public var body: some View {
        NavigationSplitView {
            list.navigationSplitViewColumnWidth(min: 220, ideal: 300, max: 440)
        } detail: {
            detail
        }
        .navigationTitle(L("Saved Plans"))
        .frame(minWidth: 760, idealWidth: 1_100, minHeight: 400, idealHeight: 640)
        .onAppear { model.load() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in model.load() }
        .confirmationDialog(
            L("Delete this saved plan?"), isPresented: Binding(get: { model.toDelete != nil }, set: { if !$0 { model.toDelete = nil } })
        ) {
            Button(L("Delete"), role: .destructive) { model.delete() }
        } message: {
            Text(L("Its note and the saved time are deleted with it. This cannot be undone."))
        }
    }

    @ViewBuilder
    private var list: some View {
        if let failure = model.failure {
            ContentUnavailableView(L("Saved plans could not be read"), systemImage: "exclamationmark.triangle", description: Text(verbatim: failure))
        } else if model.records.isEmpty {
            ContentUnavailableView(
                L("No Saved Plans"), systemImage: "clock.badge.checkmark",
                description: Text(L("Save for Replay in a plan or a result keeps its plan here."))
            )
        } else {
            List(model.records, selection: $model.selectedID) { record in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: record.sql.split(whereSeparator: \.isWhitespace).prefix(60).joined(separator: " "))
                        .font(.callout.monospaced())
                        .lineLimit(2)
                    Text(verbatim: model.line(of: record))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .contextMenu { Button(L("Delete…"), role: .destructive) { model.toDelete = record.id } }
            }
            .onDeleteCommand { model.toDelete = model.selectedID }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let shown = model.shown {
            SavedPlanDetail(shown: shown, model: model).id(shown.record.id)
        } else {
            ContentUnavailableView(L("Select a Plan"), systemImage: "sidebar.left")
        }
    }
}

private struct SavedPlanDetail: View {
    let shown: SavedPlansModel.Shown
    let model: SavedPlansModel
    @State private var note: String
    @State private var showsOriginal = false

    init(shown: SavedPlansModel.Shown, model: SavedPlansModel) {
        self.shown = shown
        self.model = model
        _note = State(initialValue: shown.record.note ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: BerryTheme.Space.sm) {
                TextField(L("Note"), text: $note)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.keep(note: note, of: shown.record.id) }
                    .onDisappear { model.keep(note: note, of: shown.record.id) }
                if case .success(let opened) = shown.content {
                    PlanCompareMenu(
                        shown: ComparedPlan(plan: opened.plan, place: .saved(shown.record)), library: model.library(for: shown.record)
                    )
                    PlanActions(plan: opened.result, buffer: opened.buffer, showsOriginal: $showsOriginal)
                }
                Button(L("Delete…"), systemImage: "trash") { model.toDelete = shown.record.id }.labelStyle(.iconOnly)
            }
            .padding(BerryTheme.Space.sm)
            Divider()
            switch shown.content {
            case nil: ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .success(let opened):
                PlanResultView(plan: opened.result, buffer: opened.buffer, showsOriginal: showsOriginal)
                Divider()
                PlanDocumentView(text: shown.record.sql, label: L("Statement")).frame(height: 90)
            case .failure(let problem):
                ContentUnavailableView(PlanComparisonText.problem(problem), systemImage: "exclamationmark.triangle")
            }
        }
    }
}

@MainActor
@Observable
final class SavedPlansModel {
    struct Opened {
        let plan: KeptPlan
        let result: PlanResult
        let buffer: ResultBuffer
    }

    struct Shown {
        let record: SavedPlanRecord
        /// Nil while it is read.
        var content: Result<Opened, KeptPlan.Problem>?
    }

    private(set) var records: [SavedPlanRecord] = []
    private(set) var failure: String?
    private(set) var shown: Shown?
    var toDelete: UUID?
    var selectedID: UUID? {
        didSet { if selectedID != oldValue { open() } }
    }
    @ObservationIgnored private var store: BerryStore?
    @ObservationIgnored private let openStore: @MainActor () throws -> BerryStore
    @ObservationIgnored private var connections: [UUID: ConnectionProfile] = [:]
    @ObservationIgnored private(set) var reading: Task<Void, Never>?

    init(openStore: @escaping @MainActor () throws -> BerryStore = { try StoreUpgrade.shared.open() }) { self.openStore = openStore }

    func load() {
        do {
            let store = try store ?? openStore()
            self.store = store
            records = try store.savedPlans()
            connections = Dictionary(try store.allProfiles().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            failure = nil
            if let selectedID, !records.contains(where: { $0.id == selectedID }) { self.selectedID = nil }
        } catch {
            failure = error.localizedDescription
        }
    }

    func connection(of record: SavedPlanRecord) -> String { connections[record.profileID]?.name ?? L("Deleted connection") }

    /// What the list says below the statement.
    func line(of record: SavedPlanRecord) -> String {
        // Of a deleted connection nothing here tells the engine.
        let hasDatabases = connections[record.profileID]?.hasDatabases ?? true
        return connection(of: record) + " · " + PlanComparisonText().save(record, hasDatabases: hasDatabases)
    }

    func library(for record: SavedPlanRecord) -> PlanLibrary { PlanLibrary(store: store, profileID: record.profileID) }

    private func open() {
        reading?.cancel()
        guard let record = records.first(where: { $0.id == selectedID }) else { return shown = nil }
        shown = Shown(record: record)
        let connection = self.connection(of: record), library = self.library(for: record)
        reading = Task {
            let content: Result<Opened, KeptPlan.Problem>
            do throws(KeptPlan.Problem) {
                let plan = try library.load(record).plan
                let raw = plan.raw
                var result = PlanResult(plan, statement: record.sql, connectionName: connection)
                let reading = await PlanResult.read(raw, statement: plan.statement ?? "", objects: [], driver: plan.engine.driver)
                switch reading {
                case .unreadable(let isTooLarge): throw isTooLarge ? .tooLarge : .damaged
                case .noSteps: throw .noSteps
                default: result.reading = reading
                }
                content = .success(Opened(plan: plan, result: result, buffer: await ResultBuffer(raw)))
            } catch {
                content = .failure(error)
            }
            guard !Task.isCancelled, shown?.record.id == record.id else { return }
            shown?.content = content
        }
    }

    func keep(note: String, of id: UUID) {
        let kept = ReplaySaveButton.kept(note)
        guard let index = records.firstIndex(where: { $0.id == id }), records[index].note != kept else { return }
        do {
            try store?.setNote(kept, ofQueryReplay: id)
            records[index].note = kept
        } catch {
            failure = error.localizedDescription
        }
    }

    func delete() {
        guard let id = toDelete else { return }
        toDelete = nil
        do {
            try store?.deleteQueryReplaySnapshots(ids: [id])
            if selectedID == id { selectedID = nil }
            load()
        } catch {
            failure = error.localizedDescription
        }
    }
}

extension ResultBuffer {
    /// A plan that is there already.
    convenience init(_ plan: RawPlan) async {
        self.init()
        consume(AsyncThrowingStream { continuation in
            continuation.yield(.columns(plan.columns))
            continuation.yield(.rows(plan.rows))
            continuation.yield(.complete(QueryStats(rowsAffected: nil, duration: plan.duration)))
            continuation.finish()
        })
        await waitUntilFinished()
    }
}
