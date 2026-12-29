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

    @Test(arguments: [".", ".."])
    func backupsFolderKeyIsNeverADotComponent(key: String) {
        #expect(![".", ".."].contains(BackupsFolder.sanitize(key)))
    }

    @Test func backupsFolderKeyKeepsItsExistingMapping() {
        #expect(BackupsFolder.sanitize("3F2504E0-4F89-11D3-9A0C-0305E82C3301") == "3F2504E0-4F89-11D3-9A0C-0305E82C3301")
        #expect(BackupsFolder.sanitize("My DB/eu") == "My_DB_eu")
        #expect(BackupsFolder.sanitize("") == "default")
    }

    @Test func aDeletedBackupIsInTheTrash() throws {
        let file = try backup(in: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        var place: URL?
        let outcome = try BackupsFolder.delete(file) {
            place = try BackupsFolder.moveToTrash($0)
            return place
        }
        defer { if let place { try? FileManager.default.removeItem(at: place) } }
        #expect(outcome == .inTrash)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        // Only that it left its folder for another place: the test does not
        // depend on being allowed to read the Trash.
        #expect(place != nil && place != file.url)
    }

    /// A Trash that refuses: the file stays until a person says that it may
    /// go for good.
    @Test func aBackupThatCannotGoToTheTrashIsRemovedOnlyWhenAskedTo() throws {
        let file = try backup(in: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let refusal = CocoaError(.featureUnsupported)
        var askedCount = 0
        let outcome = try BackupsFolder.delete(file) { _ in
            askedCount += 1
            throw refusal
        }
        #expect(outcome == .refused(reason: refusal.localizedDescription))
        #expect(FileManager.default.fileExists(atPath: file.url.path))

        let confirmed = try BackupsFolder.delete(file, isConfirmed: true) { _ in
            askedCount += 1
            return nil
        }
        #expect(confirmed == .removed)
        #expect(!FileManager.default.fileExists(atPath: file.url.path))
        #expect(askedCount == 1)
    }

    /// The real Trash refuses a file whose folder cannot be changed, and so
    /// does the removal after the question: the reason is shown.
    @Test func aBackupInAFolderThatCannotBeChangedStays() throws {
        let file = try backup(in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        guard case .refused = try BackupsFolder.delete(file) else {
            Issue.record("moved to the Trash out of a folder that cannot be changed")
            return
        }
        #expect(throws: CocoaError.self) { try BackupsFolder.delete(file, isConfirmed: true) }
        #expect(FileManager.default.fileExists(atPath: file.url.path))
    }

    /// A restore of a bundle reads its files one after the other, so the
    /// bundle must not be moved away under it.
    @Test(arguments: [UnsavedWork.Item.runningRestore(of: "shop", isUndone: false), .runningReplace(of: "shop")])
    func aBackupThatIsBeingRestoredIsKnown(restore: UnsavedWork.Item) async throws {
        let running = RunningWorkList()
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        #expect(!running.isRestoring("shop"))
        running.start(restore) { _ in for await _ in released { break } }
        running.start(.runningBackup(of: "stock")) { _ in }
        #expect(running.isRestoring("shop"))
        #expect(!running.isRestoring("stock") && !running.isRestoring("other"))
        release.yield()
        try await waitUntil { !running.isRestoring("shop") }
        #expect(!running.isRestoring("shop"))
    }
}
