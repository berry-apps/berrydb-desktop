import BerryCore
import Foundation
import Testing

@testable import BerryUI

/// The list of past backups.
@MainActor
@Suite("Backup manager")
struct BackupManagerTests {
    private func backup(in folder: URL) throws -> BackupFile {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("berry-\(UUID().uuidString).sql")
        try Data("backup".utf8).write(to: file)
        return BackupFile(url: file, modified: Date(), isBundle: false)
    }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BackupManager-\(UUID().uuidString)")

    @Test func aDeletedBackupIsInTheTrash() throws {
        let file = try backup(in: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let place = try #require(try WorkspaceViewModel(storePath: ":memory:").deleteBackup(file))
        defer { try? FileManager.default.removeItem(at: place) }
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(FileManager.default.fileExists(atPath: place.path))
    }

    /// As on a volume without a Trash, the file cannot be moved there.
    @Test func aBackupThatCannotGoToTheTrashStays() throws {
        let file = try backup(in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let workspace = try WorkspaceViewModel(storePath: ":memory:")
        #expect(throws: CocoaError.self) { try workspace.deleteBackup(file) }
        #expect(FileManager.default.fileExists(atPath: file.url.path))
    }
}
