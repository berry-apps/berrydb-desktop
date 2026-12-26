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

    /// Each jump host's key file is opened through its own bookmark, and
    /// one that is gone names that jump host.
    @Test func aJumpHostKeyIsFollowedAndAGoneOneIsNamed() throws {
        let (directory, file) = try makeFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = directory.appendingPathComponent("other_key")
        try Data("y".utf8).write(to: other)
        let first = SSHJumpHostProfile(
            host: "edge", username: "hop", keyPath: file.path, keyBookmark: try FileBookmark.make(for: file))
        let second = SSHJumpHostProfile(
            host: "inner", username: "hop", keyPath: other.path, keyBookmark: try FileBookmark.make(for: other))
        let profile = ConnectionProfile(
            driverID: "postgres", name: "P", host: "db", sshEnabled: true, sshHost: "bastion", sshUsername: "ops",
            sshJumpHosts: [first, second])
        let renamed = directory.appendingPathComponent("renamed_key")
        try FileManager.default.moveItem(at: file, to: renamed)

        let access = try ProfileFileAccess.open(profile).get()
        #expect(access.needsSaving)
        #expect(access.tokens.count == 2)
        #expect(URL(fileURLWithPath: try #require(access.effective.sshJumpHosts[0].keyPath)).resolvingSymlinksInPath()
            == renamed.resolvingSymlinksInPath())
        #expect(access.stored.sshJumpHosts[0].keyBookmark != first.keyBookmark)
        #expect(access.stored.sshJumpHosts[1] == second)

        try FileManager.default.removeItem(at: other)
        guard case let .failure(needed) = ProfileFileAccess.open(profile) else {
            Issue.record("expected a failure")
            return
        }
        #expect(needed.field == .jumpHostKey(second.id))
        #expect(needed.lastPath == other.path)
    }

    @Test func aJumpHostKeyIsReadAndWrittenThroughItsField() {
        let jump = SSHJumpHostProfile(host: "edge", username: "hop", keyPath: "/keys/a")
        var profile = ConnectionProfile(driverID: "postgres", name: "P", sshJumpHosts: [jump])
        let field = ProfileFileField.jumpHostKey(jump.id)
        #expect(ProfileFileField.fields(of: profile).contains(field))
        #expect(profile[keyPath: field.path] == "/keys/a")
        profile[keyPath: field.path] = "/keys/b"
        profile[keyPath: field.bookmark] = Data([1])
        #expect(profile.sshJumpHosts == [
            SSHJumpHostProfile(id: jump.id, host: "edge", username: "hop", keyPath: "/keys/b", keyBookmark: Data([1])),
        ])
        // A host no longer in the list reads as no file and ignores writes.
        let gone = ProfileFileField.jumpHostKey(UUID())
        #expect(profile[keyPath: gone.path] == nil)
        profile[keyPath: gone.path] = "/keys/c"
        #expect(profile.sshJumpHosts.count == 1)
    }

    /// A company tool puts a new certificate where the old one was. The
    /// bookmark still leads to the old one when it was only moved away.
    @Test func aCertificateIsReadWhereItsPathSays() throws {
        let (directory, file) = try makeFile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let bookmark = try FileBookmark.make(for: file)
        let jump = SSHJumpHostProfile(
            host: "edge", username: "hop", certificatePath: file.path, certificateBookmark: bookmark)
        var profile = ConnectionProfile(driverID: "postgres", name: "P", sshJumpHosts: [jump])
        profile.sshCertificatePath = file.path
        profile.sshCertificateBookmark = bookmark
        try FileManager.default.moveItem(at: file, to: directory.appendingPathComponent("yesterday"))
        try Data("new".utf8).write(to: file)

        let renewed = try ProfileFileAccess.open(profile).get()
        #expect(renewed.effective.sshCertificatePath == file.path)
        #expect(renewed.effective.sshJumpHosts[0].certificatePath == file.path)

        // One that is gone is for the tunnel to report: it names the file.
        try FileManager.default.removeItem(at: directory)
        let gone = try ProfileFileAccess.open(profile).get()
        #expect(gone.effective.sshCertificatePath == file.path)
        #expect(gone.effective.sshJumpHosts[0].certificatePath == file.path)
    }

    @Test func aProfileWithoutFilesNeedsNothing() throws {
        let profile = ConnectionProfile(driverID: "postgres", name: "P", host: "db.example")
        let access = try ProfileFileAccess.open(profile).get()
        #expect(access.needsSaving == false)
        #expect(access.tokens.isEmpty)
    }
}
