import AppKit
import BerryCore
import BerryDriverKit
import BerryGraph
import BerryStore
import Foundation
import UniformTypeIdentifiers

/// A plan to compare, with what tells it from the others.
struct ComparedPlan: Sendable {
    enum Place: Sendable, Equatable {
        /// The plan in front.
        case shown
        case saved(SavedPlanRecord)
        /// The title of the tab.
        case tab(String)
        /// The name of the file.
        case file(String)
    }

    var plan: KeptPlan
    var place: Place

    /// When it was made; a file does not tell.
    var takenAt: Date? { plan.takenAt }
}

/// Where the plans to compare with come from: saves in the store, other tabs
/// and files. Nothing here reaches a server.
@MainActor
struct PlanLibrary {
    var store: BerryStore?
    var profileID: UUID?
    /// Whether the licence includes saves.
    var maySave = true
    var objects: [SchemaObject] = []
    /// The plans of the open tabs, by their result.
    var openPlans: () -> [(id: EditorResult.ID, title: String, plan: KeptPlan)] = { [] }

    // MARK: Saves

    /// The saves of the query that `plan` is of, newest first.
    func saves(of plan: KeptPlan) -> [SavedPlanRecord] {
        guard let store, let profileID, let statement = plan.statement else { return [] }
        return (try? store.savedPlans(of: (profileID, QueryReplayRecord.hash(of: statement)))) ?? []
    }

    /// The saves of the same query as `shown`. The plan of a saved run is of
    /// the statement with its row limit, and the save goes by the one without.
    func saves(like shown: ComparedPlan) -> [SavedPlanRecord] {
        var plan = shown.plan
        if case .saved(let record) = shown.place { plan.statement = record.sql }
        return saves(of: plan)
    }

    func load(_ record: SavedPlanRecord) throws(KeptPlan.Problem) -> ComparedPlan {
        guard let text = try? store?.keptPlan(id: record.id) else { throw .damaged }
        return ComparedPlan(plan: try KeptPlan(stored: text), place: .saved(record))
    }

    /// Saves a plan whose statement did not run in the tab.
    func save(_ plan: KeptPlan, isMeasured: Bool, milliseconds: Double?, note: String?) -> ReplaySaveOutcome {
        guard maySave else { return .notSaved(.featureUnavailable) }
        guard let profileID else { return .notSaved(.noProfile) }
        guard let store else { return .notSaved(.noStore) }
        let statement = plan.statement ?? ""
        // A plan repeats the values of its statement.
        guard SQLSecretRedactor.redact(statement, driver: plan.engine.driver) == statement else { return .notSaved(.password) }
        guard let text = plan.stored else { return .notSaved(.tooLarge) }
        do {
            try store.saveQueryReplaySnapshot(QueryReplaySnapshotRecord(
                profileID: profileID, queryHash: QueryReplayRecord.hash(of: statement), sql: statement,
                ts: plan.takenAt ?? Date(), durationMS: milliseconds ?? 0, planKind: isMeasured ? .actual : .estimated,
                keptPlan: text, note: note, isPlanOnly: true
            ))
            return .saved(comparison: nil, plan: isMeasured ? .actual : .estimated)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }

    /// What the schema history has on the tables of two saves of one
    /// connection. Nil where there is no such history to look in.
    func schemaChanges(
        between before: ComparedPlan, and after: ComparedPlan, tables: [PlanObject]
    ) async -> (entries: [GraphReader.ChangeEntry], isWhole: Bool)? {
        guard case .saved(let first) = before.place, case .saved(let second) = after.place, let store,
              first.profileID == second.profileID
        else { return nil }
        let names = tables.map { (database: $0.schema, name: $0.name) }
        return await Task.detached(priority: .userInitiated) {
            let from = min(first.ts, second.ts), through = max(first.ts, second.ts)
            return try? GraphReader(store: store).changes(profileID: first.profileID, of: names, from: from, through: through)
        }.value
    }

    // MARK: Files

    /// Asks for a file. Nil when none was chosen.
    static func chooseFile() -> URL? {
        let panel = NSOpenPanel()
        // SQL Server's tools name their files `.sqlplan`.
        panel.allowedContentTypes = [.json, .xml, .plainText] + [UTType(filenameExtension: "sqlplan")].compactMap(\.self)
        panel.message = L("Choose a plan that PostgreSQL, MySQL or MariaDB wrote as JSON, or a .sqlplan file of SQL Server.")
        return panel.runModal() == .OK ? panel.url : nil
    }

    nonisolated static func open(_ file: URL) throws(KeptPlan.Problem) -> ComparedPlan {
        // Not read when it is far too large to be a plan.
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size <= 64 << 20 else { throw .tooLarge }
        guard let data = try? Data(contentsOf: file) else { throw .damaged }
        return ComparedPlan(plan: try KeptPlan(file: data), place: .file(file.lastPathComponent))
    }
}

extension WorkspaceViewModel {
    /// For the plans of the active connection.
    var planLibrary: PlanLibrary {
        PlanLibrary(
            store: store, profileID: activeProfileID, maySave: intelligenceEntitled, objects: objects,
            openPlans: { [weak self] in
                (self?.tabs ?? []).flatMap { tab in
                    guard case .editor(let document) = tab else { return [(id: EditorResult.ID, title: String, plan: KeptPlan)]() }
                    let results = document.results.filter { $0.plan?.kept != nil }
                    return results.enumerated().compactMap { index, result in
                        guard let plan = result.plan?.kept else { return nil }
                        return (result.id, results.count > 1 ? "\(document.title) (\(index + 1))" : document.title, plan)
                    }
                }
            }
        )
    }
}
