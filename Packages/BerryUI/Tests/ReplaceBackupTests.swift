import AppKit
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
