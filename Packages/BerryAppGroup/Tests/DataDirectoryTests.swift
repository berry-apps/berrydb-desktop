@testable import BerryAppGroup
import Foundation
import Testing

/// Every folder here is a throwaway one; the group container and
/// Application Support are never touched.
@Suite("Data directory")
struct DataDirectoryTests {
    private final class Folder {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("berrydb-data-directory-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private let legacy = URL(fileURLWithPath: "/nonexistent/Application Support/BerryDB", isDirectory: true)

    @Test func withoutAGroupContainerTheLegacyFolderIsUsed() {
        #expect(DataDirectory.resolve(groupContainer: nil, legacy: legacy) == legacy)
    }

    /// Until the migration has finished, the data is still in the legacy
    /// folder, so the group container is not used yet.
    @Test func aGroupContainerWithoutTheMarkerIsNotUsed() throws {
        let group = try Folder()
        #expect(DataDirectory.resolve(groupContainer: group.url, legacy: legacy) == legacy)
    }

    @Test func aGroupContainerWithTheMarkerIsUsed() throws {
        let group = try Folder()
        try Data().write(to: group.url.appendingPathComponent(DataDirectory.migrationMarkerName))
        #expect(DataDirectory.resolve(groupContainer: group.url, legacy: legacy) == group.url)
    }

    /// Every path in the process comes from one answer: a marker written
    /// later, by a migration that ran after the first lookup, does not move
    /// half of the app's files to another folder.
    @Test func theFolderIsResolvedOnce() throws {
        let group = try Folder()
        let cache = DataDirectory.ResolvedOnce()
        var lookups = 0
        let resolve = {
            lookups += 1
            return DataDirectory.resolve(groupContainer: group.url, legacy: legacy)
        }

        #expect(!cache.isResolved)
        let first = cache.value(resolve)
        try Data().write(to: group.url.appendingPathComponent(DataDirectory.migrationMarkerName))
        let second = cache.value(resolve)

        #expect(cache.isResolved)
        #expect(first == legacy)
        #expect(second == legacy)
        #expect(lookups == 1)
    }

    /// The test runner has no application-groups entitlement.
    @Test func unentitledProcessUsesTheLegacyFolder() {
        let expected = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BerryDB", isDirectory: true)
        #expect(DataDirectory.legacy() == expected)
        #expect(DataDirectory.current() == expected)
    }
}
