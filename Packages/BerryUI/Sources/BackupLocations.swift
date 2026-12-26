import BerryCore
import Foundation

/// A folder with backups of a connection.
struct BackupLocation: Sendable {
    let url: URL
    /// Set for a folder that a person chose, and keeps it open for the app.
    private let access: AccessToken?

    var isChosen: Bool { access != nil }

    init(url: URL, access: AccessToken? = nil) {
        self.url = url
        self.access = access
    }
}

/// Where the backups of one connection are: the app's own folder and those a
/// person chose for it. Kept in user defaults per connection, so the store
/// needs no migration.
@MainActor
struct BackupLocations {
    /// See `WorkspaceViewModel.backupKey`.
    let key: String
    var defaults = UserDefaults.standard
    /// Older ones leave the list; their backups stay where they are.
    private static let limit = 8

    /// Bookmarks, the folder for the next backup first. Empty data stands for
    /// the app's own folder.
    private var stored: [Data] {
        get { defaults.array(forKey: storageKey) as? [Data] ?? [] }
        nonmutating set { defaults.set(Array(newValue.prefix(Self.limit)), forKey: storageKey) }
    }

    private var storageKey: String { "berry.backup.folders.\(key)" }
    private var own: BackupLocation { BackupLocation(url: BackupsFolder.directory(forKey: key)) }

    /// The folder for the next backup first, and always the app's own. One
    /// that cannot be reached now, as on a disk that is not connected, is
    /// left out and stays stored.
    var all: [BackupLocation] {
        var locations = stored.compactMap { $0.isEmpty ? own : Self.location($0) }
        if !locations.contains(where: { !$0.isChosen }) { locations.append(own) }
        return locations
    }

    var current: BackupLocation { all[0] }

    /// Writes the next backups to `folder`, or to the app's own when nil.
    func choose(_ folder: URL?) throws {
        let folder = folder?.standardizedFileURL == own.url.standardizedFileURL ? nil : folder
        let bookmark = try folder.map(FileBookmark.make(for:)) ?? Data()
        let others = stored.filter { other in
            guard let folder else { return !other.isEmpty }
            return other.isEmpty || Self.location(other)?.url.standardizedFileURL != folder.standardizedFileURL
        }
        stored = [bookmark] + others
    }

    private static func location(_ bookmark: Data) -> BackupLocation? {
        guard let resolved = try? FileBookmark.resolve(bookmark) else { return nil }
        let access = resolved.startAccess()
        guard FileManager.default.fileExists(atPath: resolved.url.path) else { return nil }
        return BackupLocation(url: resolved.url, access: access)
    }
}
