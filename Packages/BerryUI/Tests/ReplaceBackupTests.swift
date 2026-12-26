import AppKit
import BerryCore
import Foundation
import os
import Testing

@testable import BerryUI

/// A new backup does not take the place of an earlier one without a word.
@MainActor
@Suite("Replacing a backup")
struct ReplaceBackupTests {
    private func inFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    @Test func theFirstFreeNameIsOffered() async throws {
        try await inFolder { folder in
            #expect(BackupsFolder.freeName("shop", isBundle: false, in: folder) == "shop")
            for name in ["shop.sql", "shop 2.sql", "a_b"] {
                try Data().write(to: folder.appendingPathComponent(name))
            }
            #expect(BackupsFolder.freeName("shop", isBundle: false, in: folder) == "shop 3")
            #expect(BackupsFolder.freeName("shop", isBundle: true, in: folder) == "shop")
            #expect(BackupsFolder.freeName("a/b", isBundle: true, in: folder) == "a/b 2")
        }
    }

    /// Two windows of one connection offer the same name when neither backup
    /// is in the folder yet, and the one done last would replace the other.
    @Test func aNameBeingWrittenIsTaken() async throws {
        try await inFolder { folder in
            let url = folder.appendingPathComponent("shop.sql")
            try await PartialFile.write(to: url) { @Sendable partial in
                #expect(BackupsFolder.freeName("Shop", isBundle: false, in: folder) == "Shop 2")
                await #expect(throws: PartialFile.AlreadyBeingWritten.self) {
                    try await PartialFile.write(to: url) { @Sendable _ in }
                }
                try Data("first".utf8).write(to: partial)
            }
            #expect(try String(contentsOf: url, encoding: .utf8) == "first")
            try await PartialFile.write(to: url) { @Sendable partial in try Data("second".utf8).write(to: partial) }
        }
    }

    /// A run that was killed leaves its part behind, under a name that no
    /// list shows, with the data of the database in it.
    @Test func partsOfDeadRunsAreRemoved() async throws {
        try await inFolder { folder in
            let recent = ".\(UUID().uuidString).partial", old = ".\(UUID().uuidString).partial", other = ".download.partial"
            for name in [old, recent, other] { try Data("rows".utf8).write(to: folder.appendingPathComponent(name)) }
            for name in [old, other] {
                let path = folder.appendingPathComponent(name).path
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * 86400)], ofItemAtPath: path)
            }
            try await PartialFile.write(to: folder.appendingPathComponent("shop.sql")) { @Sendable partial in try Data().write(to: partial) }
            // One of another program is not touched.
            #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.path)) == [recent, other, "shop.sql"])
        }
    }

    @Test func aNameStaysInTheFolder() async throws {
        try await inFolder { folder in
            #expect(BackupsFolder.url(for: " ../shop ", isBundle: false, in: folder).lastPathComponent == ".._shop.sql")
            #expect(BackupsFolder.url(for: "..", isBundle: true, in: folder).deletingLastPathComponent().path == folder.path)
        }
    }

    @Test func onlyATakenNameIsAskedAbout() async throws {
        try await inFolder { folder in
            let url = folder.appendingPathComponent("shop.sql")
            var asked: [String] = []
            let free = try await ReplaceBackupAlert.mayWrite(to: url) { asked.append($0); return false }
            #expect(free && asked.isEmpty)
            try Data("-- BerryDB backup — shop\n".utf8).write(to: url)
            let declined = try await ReplaceBackupAlert.mayWrite(to: url) { asked.append($0); return false }
            let agreed = try await ReplaceBackupAlert.mayWrite(to: url) { asked.append($0); return true }
            #expect(!declined && agreed)
            #expect(asked == ["shop.sql", "shop.sql"])
        }
    }

    /// To open the earlier one can wait for a download, during which the
    /// window has to answer and Cancel to count.
    @Test func theEarlierBackupIsNotOpenedOnTheMainThread() async throws {
        try await inFolder { folder in
            let url = folder.appendingPathComponent("shop.sql")
            try Data("-- BerryDB backup — shop\n".utf8).write(to: url)
            let wasOnMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)
            let isBackup: @Sendable (URL) -> Bool = { _ in
                wasOnMain.withLock { $0 = Thread.isMainThread }
                return true
            }
            let mayWrite = try await ReplaceBackupAlert.mayWrite(to: url, ask: { _ in true }, isBackup: isBackup)
            let onMain: Bool? = wasOnMain.withLock { $0 }
            #expect(mayWrite && onMain == false)

            let asked = OSAllocatedUnfairLock(initialState: false)
            let cancelled = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await ReplaceBackupAlert.mayWrite(to: url, ask: { _ in
                    asked.withLock { $0 = true }
                    return true
                }, isBackup: isBackup)
            }
            await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
            let isAsked: Bool = asked.withLock { $0 }
            #expect(!isAsked)
        }
    }

    /// A folder of the user can have the name of the backup.
    @Test func onlyABackupIsReplaced() async throws {
        try await inFolder { folder in
            let project = folder.appendingPathComponent("shop"), text = folder.appendingPathComponent("shop.sql")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try Data("let a = 1".utf8).write(to: project.appendingPathComponent("main.swift"))
            try Data("SELECT 1;".utf8).write(to: text)
            for url in [project, text] {
                let isAllowed = (try? await ReplaceBackupAlert.mayWrite(to: url) { _ in true }) ?? false
                #expect(!isAllowed, "\(url.lastPathComponent)")
            }
        }
    }

    /// Saves "mine" at `url`, on which `meanwhile` is done while it is made.
    private func save(at url: URL, _ meanwhile: @escaping @Sendable (URL) throws -> Void) async throws -> BackupPlace {
        let aside = url.deletingLastPathComponent().appendingPathComponent("aside")
        let place = BackupPlace(url, toTrash: { old in
            try FileManager.default.moveItem(at: old, to: aside)
            return aside
        })
        try await PartialFile.write(to: url, makingRoom: { place.makeRoom(at: $0) }) { @Sendable partial in
            try meanwhile(url)
            try Data("mine".utf8).write(to: partial)
        }
        return place
    }

    /// Hours can pass between the question and the end of the backup, and
    /// another Mac can have saved one to the same place by then.
    @Test func onlyWhatWasThereAtTheStartIsReplaced() async throws {
        let earlier = Data("-- BerryDB backup — shop\n".utf8), later = Data("-- BerryDB backup — of another Mac\n".utf8)
        func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
        for wasThere in [false, true] {
            try await inFolder { folder in
                let url = folder.appendingPathComponent("shop.sql")
                if wasThere { try earlier.write(to: url) }
                let place = try await save(at: url) { try later.write(to: $0) }
                #expect(place.savedInstead?.lastPathComponent == "shop 2.sql")
                #expect(try text(url) == String(decoding: later, as: UTF8.self))
                #expect(try text(folder.appendingPathComponent("shop 2.sql")) == "mine")
            }
        }
        try await inFolder { folder in
            let url = folder.appendingPathComponent("shop.sql.gz")
            try earlier.write(to: url)
            let place = try await save(at: url) { _ in }
            #expect(place.savedInstead == nil)
            #expect(try text(url) == "mine")
            #expect(try text(folder.appendingPathComponent("aside")) == String(decoding: earlier, as: UTF8.self))
        }
        // It was moved away meanwhile.
        try await inFolder { folder in
            let url = folder.appendingPathComponent("shop.sql")
            try earlier.write(to: url)
            let place = try await save(at: url) { try FileManager.default.removeItem(at: $0) }
            #expect(place.savedInstead == nil)
            #expect(try text(url) == "mine")
        }
    }

    /// The app sees no file through it, and nothing can be moved to its place,
    /// so the finished backup would be lost.
    @Test func aLinkThatLeadsNowhereTakesItsName() async throws {
        try await inFolder { folder in
            let url = folder.appendingPathComponent("shop.sql")
            func link(_ url: URL) throws { try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: "gone.sql") }
            func text(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
            try link(url)
            #expect(BackupsFolder.freeName("shop", isBundle: false, in: folder) == "shop 2")
            await #expect(throws: NotABackup.self) { _ = try await ReplaceBackupAlert.mayWrite(to: url, ask: { _ in true }) }

            // It appeared while the backup was made.
            try FileManager.default.removeItem(at: url)
            let place = try await save(at: url) { place in
                try FileManager.default.createSymbolicLink(atPath: place.path, withDestinationPath: "gone.sql")
            }
            #expect(place.savedInstead?.lastPathComponent == "shop 2.sql")
            #expect(try text("shop 2.sql") == "mine")

            let other = folder.appendingPathComponent("other.sql")
            try link(other)
            try await PartialFile.write(to: other) { @Sendable partial in try Data("new".utf8).write(to: partial) }
            #expect(try text("other.sql") == "new")
        }
    }

    /// Its name is said, and not that of the hidden part.
    @Test func aFolderThatMayNotBeWrittenToIsNamed() async throws {
        try await inFolder { folder in
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            let error = await #expect(throws: PartialFile.FolderNotWritable.self) {
                try await PartialFile.write(to: folder.appendingPathComponent("shop.sql")) { @Sendable (_: URL) async throws -> Void in
                    Issue.record("The backup was begun.")
                }
            }
            #expect(error?.folder == folder.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
    }

    /// A bundle is told by its manifest.
    @Test func aBundleThatAppearedLaterStays() async throws {
        try await inFolder { folder in
            let url = BackupsFolder.url(for: "shop", isBundle: true, in: folder)
            let place = BackupPlace(url, toTrash: { $0 })
            func write(_ manifest: String) throws {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try Data(manifest.utf8).write(to: url.appendingPathComponent("manifest.json"))
            }
            try write("{}")
            #expect(place.makeRoom(at: url).lastPathComponent == "shop 2")
            #expect(BackupPlace(url, toTrash: { $0 }).makeRoom(at: url) == url)
            let agreed = BackupPlace(url, toTrash: { $0 })
            try write("{ }")
            #expect(agreed.makeRoom(at: url).lastPathComponent == "shop 2")
        }
    }

    /// The window stays open for a backup that is not what was asked for.
    @Test func whatIsSaidBeforeTheWindowCloses() {
        #expect(FinishedBackup(missing: [], otherName: nil) == nil)
        let missing = [BackupDetails.Missing(name: "users", reason: "not allowed")]
        #expect(FinishedBackup(missing: missing, otherName: nil)?.missing == missing)
        #expect(FinishedBackup(missing: [], otherName: "shop 2.sql")?.otherName == "shop 2.sql")
    }

    @Test func returnAndEscapeKeepTheEarlierBackup() {
        let alert = ReplaceBackupAlert.make(for: "shop.sql")
        #expect(alert.buttons.map(\.keyEquivalent) == ["", "\r"])
        #expect(alert.buttons[0].hasDestructiveAction)
        let escape = alert.window.contentView?.subviews.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" }
        #expect(escape?.target === alert.buttons[1])
    }
}
