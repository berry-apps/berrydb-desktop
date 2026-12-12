import BerryCore
import BerryStore
import Foundation
import Testing

@testable import BerryUI

@Suite("ProfileFileAccess")
struct ProfileFileAccessTests {
    private func makeFile() throws -> (directory: URL, file: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProfileFileAccessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("db.sqlite")
        try Data("x".utf8).write(to: file)
        return (directory, file)
    }

    @Test func renamedFileIsFollowedAndTheProfileIsToBeSaved() throws {
        let (directory, file) = try makeFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = ConnectionProfile(driverID: "sqlite", name: "S", filePath: file.path)
        profile.fileBookmark = try FileBookmark.make(for: file)
        let renamed = directory.appendingPathComponent("renamed.sqlite")
        try FileManager.default.moveItem(at: file, to: renamed)

        let access = try ProfileFileAccess.open(profile).get()

        #expect(access.needsSaving)
        #expect(URL(fileURLWithPath: try #require(access.effective.filePath)).resolvingSymlinksInPath()
            == renamed.resolvingSymlinksInPath())
        #expect(access.stored.filePath == access.effective.filePath)
        #expect(access.stored.fileBookmark != profile.fileBookmark)
    }

    @Test func aDeletedFileNamesTheFieldToChooseAgain() throws {
        let (directory, file) = try makeFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = ConnectionProfile(driverID: "sqlite", name: "S", filePath: file.path)
        profile.fileBookmark = try FileBookmark.make(for: file)
        try FileManager.default.removeItem(at: file)

        guard case let .failure(needed) = ProfileFileAccess.open(profile) else {
            Issue.record("expected a failure")
            return
        }
        #expect(needed.field == .file)
        #expect(needed.lastPath == file.path)
    }

    @Test func aProfileWithoutFilesNeedsNothing() throws {
        let profile = ConnectionProfile(driverID: "postgres", name: "P", host: "db.example")
        let access = try ProfileFileAccess.open(profile).get()
        #expect(access.needsSaving == false)
        #expect(access.tokens.isEmpty)
    }
}
