import BerryCore
import BerryCredentials
import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// Connecting a saved profile through its file bookmarks. A temporary store
/// and SQLite files; no Keychain.
@MainActor
@Suite("Workspace file access", .serialized)
struct WorkspaceFileAccessTests {
    private let store = TemporaryStoreFile()

    private func makeDatabase(in directory: URL, named name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return url
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceFileAccessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func samePath(_ lhs: String?, _ rhs: URL) -> Bool {
        lhs.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == rhs.resolvingSymlinksInPath().path
    }

    @Test func aMissingFileSetsTheErrorAndTheChoiceRequestAndHoldsNoAccess() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeDatabase(in: directory, named: "gone.sqlite")
        var profile = ConnectionProfile(driverID: "sqlite", name: "S", filePath: file.path)
        profile.fileBookmark = try FileBookmark.make(for: file)
        try FileManager.default.removeItem(at: file)
        let viewModel = try WorkspaceViewModel(storePath: store.path)

        await viewModel.connect(profile: profile)

        #expect(viewModel.session == nil)
        #expect(viewModel.fileChoiceRequest?.lastPath == file.path)
        #expect(viewModel.errorMessage?.contains(file.path) == true)
        #expect(viewModel.heldFileAccessCount == 0)
    }

    @Test func choosingTheFileAgainSavesItAndReconnects() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeDatabase(in: directory, named: "old.sqlite")
        var profile = ConnectionProfile(driverID: "sqlite", name: "S", filePath: file.path)
        profile.fileBookmark = try FileBookmark.make(for: file)
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        viewModel.save(profile: profile, secrets: ConnectionSecrets())
        try FileManager.default.removeItem(at: file)
        await viewModel.connect(profile: profile)
        #expect(viewModel.fileChoiceRequest != nil)
        let chosen = try makeDatabase(in: directory, named: "chosen.sqlite")

        await viewModel.applyChosenFile(chosen)

        #expect(viewModel.session != nil)
        #expect(viewModel.fileChoiceRequest == nil)
        #expect(viewModel.heldFileAccessCount == 1)
        let saved = try #require(viewModel.profiles.first { $0.id == profile.id })
        #expect(samePath(saved.filePath, chosen))
        let bookmark = try #require(saved.fileBookmark)
        #expect(samePath(try FileBookmark.resolve(bookmark).url.path, chosen))
        viewModel.disconnect()
        #expect(viewModel.heldFileAccessCount == 0)
    }

    /// The new path is saved while it connects, and what was kept for the file
    /// goes along: for the window that opens it, and for one that has it open.
    @Test func whatIsKeptFollowsARenamedFile() async throws {
        defer { store.remove() }
        DriverRegistry.register(SQLiteDriver.self)
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try makeDatabase(in: directory, named: "old.sqlite")
        var profile = ConnectionProfile(driverID: "sqlite", name: "S", filePath: file.path)
        profile.fileBookmark = try FileBookmark.make(for: file)
        let viewModel = try WorkspaceViewModel(storePath: store.path)
        viewModel.save(profile: profile, secrets: ConnectionSecrets())
        let earlier = try WorkspaceViewModel(storePath: store.path)
        await earlier.connect(profile: profile)
        let before = try #require(earlier.graphPlace), kept = try #require(earlier.store)
        try kept.saveDailyReview(DailyReviewRecord(profileID: profile.id, generatedAt: Date(), summaryJSON: "[]", place: before))
        try kept.changeSchemaAnnotations(profileID: profile.id, catalog: nil, opened: earlier.openedProfile) { _ in
            let text = SchemaAnnotationRecord(
                profileID: profile.id, name: "logs", kind: "table", field: "displayName", value: "Log", state: "confirmed",
                source: "person", changedAt: Date()
            )
            return (save: [text], delete: [], result: ())
        }
        let revision = earlier.findingsKey
        let renamed = directory.appendingPathComponent("new.sqlite")
        try FileManager.default.moveItem(at: file, to: renamed)

        // As the first window saved it.
        viewModel.reloadProfiles()
        await viewModel.connect(profile: try #require(viewModel.profiles.first { $0.id == profile.id }))

        let saved = try #require(viewModel.profiles.first { $0.id == profile.id })
        #expect(viewModel.session != nil && samePath(saved.filePath, renamed))
        #expect(viewModel.openedProfile?.filePath == saved.filePath)
        let place = saved.placeFingerprint(database: saved.database)
        #expect(viewModel.graphPlace == place && place != before)
        #expect(try kept.latestDailyReview(profileID: profile.id, place: place) != nil)
        #expect(try kept.schemaAnnotations(profileID: profile.id, catalog: nil).map(\.place) == [saved.placeFingerprint(database: nil)])
        #expect(earlier.graphPlace == place && earlier.openedProfile?.filePath == saved.filePath)
        #expect(earlier.findingsKey != revision)
        earlier.disconnect()
        viewModel.disconnect()
        #expect(viewModel.openedProfile == nil && viewModel.graphPlace == nil)
    }
}
