import BerryStore
import Foundation
import Observation

/// What connections deleted earlier left in the store. The settings show it
/// and delete it when somebody asks for that. The store is read and written
/// off the main thread, over a connection of its own.
@MainActor
@Observable
final class LeftoverData {
    /// Nil when there is nothing, or when the store cannot tell.
    private(set) var rows: LeftoverRows?
    private(set) var isDeleting = false
    private(set) var failure: String?
    @ObservationIgnored private var path: String?

    func find(in storeURL: () throws -> URL) async {
        // Opening a store that is not there would make one.
        guard !isDeleting, let path = try? storeURL().path, FileManager.default.fileExists(atPath: path) else { return }
        self.path = path
        failure = nil
        rows = await Task.detached(priority: .utility) { try? BerryStore(path: path).leftoverRows() }.value
    }

    /// Deletes what `rows` counted.
    func delete() async {
        guard !isDeleting, let path, let shown = rows?.connections else { return }
        isDeleting = true
        failure = nil
        defer { isDeleting = false }
        let deletion = Task.detached(priority: .userInitiated) { () throws -> LeftoverRows? in
            let store = try BerryStore(path: path)
            try store.deleteLeftoverRows(of: shown)
            return try store.leftoverRows()
        }
        do {
            rows = try await deletion.value
        } catch let damage as StoreDamage {
            failure = L("Nothing was deleted, because the file with BerryDB’s data has a problem: \(damage.report)")
        } catch {
            failure = L("The data could not be deleted: \(error.localizedDescription)")
        }
    }
}
