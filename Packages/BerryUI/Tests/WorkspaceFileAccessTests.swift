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
}
