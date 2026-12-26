import AppKit
import BerryCore
import Foundation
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
            let old = folder.appendingPathComponent(".old.partial"), recent = folder.appendingPathComponent(".recent.partial")
            for part in [old, recent] { try Data("rows".utf8).write(to: part) }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * 86400)], ofItemAtPath: old.path)
            try await PartialFile.write(to: folder.appendingPathComponent("shop.sql")) { @Sendable partial in try Data().write(to: partial) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == [".recent.partial", "shop.sql"])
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

    /// Hours can pass between the question and the end of the backup.
    @Test func whatIsThereIsLookedAtAgainInTheEnd() async throws {
        try await inFolder { folder in
            let url = folder.appendingPathComponent("shop.sql"), aside = folder.appendingPathComponent("aside")
            try Data("notes".utf8).write(to: url)
            await #expect(throws: NotABackup.self) {
                try await PartialFile.write(to: url, makingRoom: BackupsFolder.makeRoom(at:)) { @Sendable partial in
                    try Data("backup".utf8).write(to: partial)
                }
            }
            #expect(try String(contentsOf: url, encoding: .utf8) == "notes")
            try await PartialFile.write(to: url, makingRoom: { try FileManager.default.moveItem(at: $0, to: aside) }) { @Sendable partial in
                try Data("backup".utf8).write(to: partial)
            }
            #expect(try String(contentsOf: url, encoding: .utf8) == "backup")
            #expect(try String(contentsOf: aside, encoding: .utf8) == "notes")
        }
    }

    @Test func returnAndEscapeKeepTheEarlierBackup() {
        let alert = ReplaceBackupAlert.make(for: "shop.sql")
        #expect(alert.buttons.map(\.keyEquivalent) == ["", "\r"])
        #expect(alert.buttons[0].hasDestructiveAction)
        let escape = alert.window.contentView?.subviews.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" }
        #expect(escape?.target === alert.buttons[1])
    }
}
