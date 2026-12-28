import BerryGraph
import BerryStore
import Foundation
import Observation

/// The named points of one connection: the list, and the form that names
/// a version or changes a name.
@MainActor @Observable
final class SchemaPointsModel {
    enum Version: Equatable, Sendable {
        case present
        /// What the check that recorded a change found.
        case change(at: Date)
    }

    enum Screen: Equatable, Identifiable {
        case list
        case new(Version)
        case edit(SchemaPoint)

        /// One for all, so that the sheet stays open from one to the next.
        var id: Int { 0 }
    }

    /// What was typed for a version that could not be saved.
    struct Draft: Equatable {
        let version: Version
        let name: String
        let note: String
    }

    struct Work {
        /// Why no schema can be named here.
        var refusal: @MainActor () -> String? = { nil }
        /// The database the connection opens, where that is known.
        var database: @MainActor () -> String? = { nil }
        var load: @MainActor () async throws -> [SchemaPoint] = { [] }
        /// False in a window that has no connection whose points it could
        /// read.
        var hasConnection: @MainActor () -> Bool = { true }
        var add: @MainActor (_ version: Version, _ name: String, _ note: String) async throws -> Void = { _, _, _ in }
        var change: @MainActor (_ id: UUID, _ name: String, _ note: String) async throws -> Void = { _, _, _ in }
        var delete: @MainActor (UUID) async throws -> Void = { _ in }
        /// Compares with another point, or with nil with the present schema.
        var compare: @MainActor (SchemaPoint, SchemaPoint?) -> Void = { _, _ in }
    }

    /// The latest first.
    private(set) var points: [SchemaPoint] = []
    /// Why the points could not be read or deleted.
    private(set) var failure: String?
    private(set) var screen: Screen?
    var name = ""
    var note = ""
    private(set) var isSaving = false
    private(set) var savingFailure: String?
    /// Kept while somebody makes room in the list.
    private(set) var draft: Draft?

    @ObservationIgnored let work: Work
    @ObservationIgnored private(set) var saving: Task<Void, Never>?
    /// Tells the last saving from one that was cancelled.
    @ObservationIgnored private var turn = 0

    init(work: Work = Work()) { self.work = work }

    /// Whether it is known that there are none.
    var hasNone: Bool { points.isEmpty && failure == nil && work.hasConnection() }

    func load() async {
        do {
            points = try await work.load()
            failure = nil
        } catch {
            guard !(error is CancellationError) else { return }
            failure = L("The named points could not be read. \(error.localizedDescription)")
        }
    }

    func show(_ next: Screen) {
        if case let .new(version) = screen, savingFailure != nil { draft = Draft(version: version, name: name, note: note) }
        stop()
        savingFailure = nil
        switch next {
        case let .edit(point): (name, note) = (point.name, point.note)
        case let .new(version) where draft?.version == version: (name, note) = (draft?.name ?? "", draft?.note ?? "")
        case .list, .new: (name, note) = ("", "")
        }
        if case .new = next { draft = nil }
        screen = next
    }

    /// Leaves the form for the list it was opened from, or closes the sheet.
    func back() {
        if case .edit? = screen { show(.list) } else { close() }
    }

    func close() {
        stop()
        draft = nil
        screen = nil
    }

    private func stop() {
        turn += 1
        saving?.cancel()
        isSaving = false
    }

    /// Names stand in menus, pickers and headings.
    static let longestName = 200

    var canSave: Bool { !isSaving && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func save() {
        guard canSave, let screen, screen != .list else { return }
        let name = String(self.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.longestName))
        let note = self.note.trimmingCharacters(in: .whitespacesAndNewlines)
        turn += 1
        let turn = self.turn
        isSaving = true
        savingFailure = nil
        saving = Task {
            var failure: String?
            do {
                switch screen {
                case .list: break
                case let .new(version): try await work.add(version, name, note)
                case let .edit(point): try await work.change(point.id, name, note)
                }
            } catch {
                failure = SchemaPointText.failure(error)
            }
            // In a task of its own: a cancelled one reads nothing, and the
            // point can have been stored before it was cancelled.
            await Task { await load() }.value
            guard turn == self.turn else { return }
            isSaving = false
            savingFailure = failure
            // The list says what the new point covers and what could not be
            // read.
            if failure == nil { show(.list) }
        }
    }

    func delete(_ point: SchemaPoint) async {
        do {
            try await work.delete(point.id)
            await load()
        } catch {
            failure = L("The named point could not be deleted. \(error.localizedDescription)")
        }
    }

    func compare(_ point: SchemaPoint, with other: SchemaPoint?) {
        close()
        work.compare(point, other)
    }

    /// The points that have the version of each change, by the ID of the
    /// change. A point that was taken after the last check has none, since
    /// nobody knows whether the schema was still that one.
    static func points(_ points: [SchemaPoint], in marks: [SchemaChangeRecord], checkedAt: Date?) -> [Int64: [SchemaPoint]] {
        guard let checkedAt else { return [:] }
        var found: [Int64: [SchemaPoint]] = [:]
        var rest = marks[...]
        for point in points where point.takenAt <= checkedAt {
            // Both have the latest first.
            rest = rest.drop { $0.at > point.takenAt }
            if let id = rest.first?.id { found[id, default: []].append(point) }
        }
        return found
    }
}
