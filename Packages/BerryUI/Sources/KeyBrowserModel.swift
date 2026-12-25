import BerryKeyValueKit
import Foundation
import Observation

/// The keys of one key-value connection, and what is open of them. The
/// workspace holds it, so that it outlives the views.
@MainActor
@Observable
final class KeyBrowserModel {
    private struct Place: Hashable {
        let database: Int
        let key: KeyValueBytes
    }

    let capabilities: KeyValueCapabilities
    var pattern = ""
    private(set) var entries: [KeyValueEntry] = []
    private(set) var isLoading = false
    private(set) var message: String?
    private(set) var database: Int
    /// The list still shows the keys of the database that is being left.
    private(set) var isSwitchingDatabase = false
    private(set) var isDeleting = false
    private(set) var selected: KeyValueDetailModel?

    @ObservationIgnored private var nextCursor: String?
    @ObservationIgnored private let access: KeyValueAccess
    /// The open keys with something typed that is not saved. The same key can
    /// be in more than one database.
    @ObservationIgnored private var drafts: [Place: KeyValueDetailModel] = [:]

    init(capabilities: KeyValueCapabilities, database: Int, access: KeyValueAccess) {
        self.capabilities = capabilities
        self.database = database
        self.access = access
    }

    var hasMore: Bool { nextCursor != nil }

    func scan(reset: Bool) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await access.scan(pattern, reset ? nil : nextCursor)
            entries = reset ? page.entries : entries + page.entries
            nextCursor = page.nextCursor
            message = nil
        } catch {
            message = KeyValueWriteGate.message(for: error)
        }
    }

    func select(_ key: KeyValueBytes?) {
        guard key != selected?.key else { return }
        keepDraft()
        selected = key.map {
            drafts.removeValue(forKey: Place(database: database, key: $0)) ?? KeyValueDetailModel(key: $0, access: access)
        }
    }

    private func keepDraft() {
        if let selected, selected.isDirty { drafts[Place(database: database, key: selected.key)] = selected }
    }

    /// The keys with something typed that would be lost with the connection.
    var unsavedKeys: [String] {
        let open = selected.map { $0.isDirty ? [$0.key] : [] } ?? []
        return (open + drafts.keys.map(\.key)).sorted().map(\.display)
    }

    func create(_ change: KeyValueChangeSet) async -> String? {
        do {
            try await access.write(change)
        } catch {
            return KeyValueWriteGate.message(for: error)
        }
        await scan(reset: true)
        return nil
    }

    /// The write asks before it where the protection policy says so; the view
    /// shows no confirmation of its own, so every write to the store is
    /// confirmed in one place. A declined one comes back as an error and
    /// leaves the list as it is.
    func delete(_ key: KeyValueBytes) async {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            try await access.write(.delete(key: key))
        } catch {
            return message = KeyValueWriteGate.message(for: error)
        }
        if selected?.key == key { selected = nil }
        drafts[Place(database: database, key: key)] = nil
        await scan(reset: true)
    }

    /// A failed switch leaves the database, and so the picker, as it was.
    func switchDatabase(to next: Int) async {
        guard next != database, !isSwitchingDatabase else { return }
        isSwitchingDatabase = true
        let problem = await access.selectDatabase(next)
        if let problem {
            message = problem
        } else {
            // A different database is an entirely different key space.
            keepDraft()
            (selected, entries, nextCursor) = (nil, [], nil)
            database = next
        }
        isSwitchingDatabase = false
        if problem == nil { await scan(reset: true) }
    }
}
