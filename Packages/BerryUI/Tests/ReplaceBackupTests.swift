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
            #expect(await ReplaceBackupAlert.mayWrite(to: url) { asked.append($0); return false })
            #expect(asked.isEmpty)
            try Data().write(to: url)
            #expect(await !ReplaceBackupAlert.mayWrite(to: url) { asked.append($0); return false })
            #expect(await ReplaceBackupAlert.mayWrite(to: url) { asked.append($0); return true })
            #expect(asked == ["shop.sql", "shop.sql"])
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
