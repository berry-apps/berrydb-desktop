import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// What the list of backups shows of each, and where they are.
@MainActor
@Suite("List of backups")
struct BackupListTests {
    private func inFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("berry-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    @Test func theProposedNameHasTheDatabaseTheDayAndTheTime() throws {
        let date = Date(timeIntervalSince1970: 1_798_308_300), utc = try #require(TimeZone(identifier: "UTC"))
        #expect(BackupsFolder.proposedName("shop", connection: "server", at: date, timeZone: utc) == "shop 2026-12-26 18.05")
        #expect(BackupsFolder.proposedName(nil, connection: "server", at: date, timeZone: utc) == "server 2026-12-26 18.05")
    }

    @Test func eachBackupShowsWhatItSays() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(fixture.workspace.session)
            let folder = fixture.folder.appendingPathComponent("backups")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("new.sql.gz")
            try await BackupService.backUp(session, options: .init(includeData: false, isCompressed: true), to: file)
            try Data("-- BerryDB backup — shop\nSELECT 1;\n".utf8).write(to: folder.appendingPathComponent("old.sql"))
            try Data("SELECT 1;\n".utf8).write(to: folder.appendingPathComponent("script.sql"))

            let files = Dictionary(uniqueKeysWithValues: BackupsFolder.list(in: folder).map { ($0.name, $0) })
            #expect(Set(files.keys) == ["new.sql.gz", "old.sql", "script.sql"])
            let new = try #require(files["new.sql.gz"]).details
            #expect(new.server?.hasPrefix("SQLite 3") == true)
            #expect(new.database == "shop" && new.objects == 1 && new.state == .complete)
            #expect(new.hasStructure == true && new.hasData == false)
            #expect(files["new.sql.gz"]?.size ?? 0 > 0)
            let old = try #require(files["old.sql"]).details
            #expect(old == BackupDetails())
            #expect(old.stateText == L("Unknown") && old.contentsText == nil)
            // A folder that a person chose can hold any script.
            #expect(Set(BackupsFolder.list(in: folder, onlyRecognized: true).map(\.name)) == ["new.sql.gz", "old.sql"])
        }
    }

    @Test func theFolderIsRememberedForItsConnection() async throws {
        let suite = "berry-locations-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let locations = BackupLocations(key: suite, defaults: defaults)
        let own = BackupsFolder.directory(forKey: suite)
        defer { try? FileManager.default.removeItem(at: own) }
        #expect(locations.all.map(\.isChosen) == [false])
        try await inFolder { folder in
            try locations.choose(folder)
            #expect(locations.current.url.resolvingSymlinksInPath() == folder.resolvingSymlinksInPath())
            #expect(locations.all.map(\.isChosen) == [true, false])
            #expect(BackupLocations(key: "other", defaults: defaults).all.map(\.isChosen) == [false])
            // The backups in it stay in the list.
            try locations.choose(nil)
            #expect(locations.all.map(\.isChosen) == [false, true])
            try locations.choose(folder)
            #expect(locations.all.map(\.isChosen) == [true, false])
            // One that may not be read would look like one without backups.
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
            #expect(locations.all.map(\.isChosen) == [false] && locations.unreachable.count == 1)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            #expect(locations.unreachable.isEmpty)
        }
        // A folder that is gone.
        #expect(locations.all.map(\.isChosen) == [false])
        let gone = try #require(locations.unreachable.first)
        #expect(locations.unreachable.count == 1 && gone.isCurrent && gone.path.contains("berry-list-"))
        locations.forget(gone)
        #expect(locations.unreachable.isEmpty && locations.all.map(\.isChosen) == [false])
    }

    /// To read one would wait for its download.
    @Test func aBackupThatIsNotOnThisMacIsNotRead() async throws {
        try await inFolder { folder in
            let session = BundleTestConnection(documents: [.object([("a", .int(1))])]).session(kind: .vector)
            try await DataSourceBackupService.backup(session: session, to: folder.appendingPathComponent("points"), createdAt: "")
            try Data("-- BerryDB backup — shop\n".utf8).write(to: folder.appendingPathComponent("shop.sql"))
            let away = BackupsFolder.list(in: folder, onlyRecognized: true, isDownloaded: { _ in false })
            #expect(Set(away.map(\.name)) == ["points", "shop.sql"])
            #expect(away.allSatisfy { $0.details.state == .notDownloaded && $0.details.objects == nil })
            let here = BackupsFolder.list(in: folder, onlyRecognized: true)
            #expect(here.count == 2 && here.allSatisfy { $0.details.state != .notDownloaded })
            #expect(here.first { $0.isBundle }?.details.roundsNumbers == true)
        }
    }

    @Test(arguments: [false, true])
    func aBundleSaysWhatItHoldsAndIsChecked(isCompressed: Bool) async throws {
        try await inFolder { folder in
            let bundle = folder.appendingPathComponent("shop"), session = BundleTestConnection(documents: [.object([("a", .int(1))])]).session(kind: .document)
            try await DataSourceBackupService.backup(session: session, to: bundle, createdAt: "", isCompressed: isCompressed)
            let file = try #require(BackupsFolder.list(in: folder, onlyRecognized: true).first)
            #expect(file.isBundle && file.details.state == .complete && file.details.hasData == true)
            #expect(try await DataSourceBackupService.check(bundle) == .whole)

            let part = try #require(try FileManager.default.contentsOfDirectory(at: bundle, includingPropertiesForKeys: nil).first { $0.lastPathComponent.contains(".ndjson") })
            #expect(part.lastPathComponent.hasSuffix(".gz") == isCompressed)
            let bytes = try Data(contentsOf: part)
            try (bytes + Data("x".utf8)).write(to: part)
            #expect(try await DataSourceBackupService.check(bundle) == .damaged)
            await #expect(throws: DataSourceBackupService.BundleError.damaged) {
                try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
            }
            try FileManager.default.removeItem(at: part)
            #expect(try await DataSourceBackupService.check(bundle) == .damaged)
            #expect(BackupsFolder.list(in: folder).first?.details.state == .cutOff)
        }
    }

    /// The checksums are asked for also when the manifest has lost its word
    /// for them.
    @Test func aDamagedManifestDoesNotTurnTheCheckOff() async throws {
        try await inFolder { folder in
            let bundle = folder.appendingPathComponent("shop"), session = BundleTestConnection(documents: [.object([("a", .int(1))])]).session(kind: .document)
            try await DataSourceBackupService.backup(session: session, to: bundle, createdAt: "")
            let file = bundle.appendingPathComponent("manifest.json")
            let manifest = try String(contentsOf: file, encoding: .utf8)
            let damaged = manifest.replacingOccurrences(of: "hasChecksums", with: "hasChecksumz")
            #expect(damaged != manifest)
            try Data(damaged.utf8).write(to: file)
            #expect(try await DataSourceBackupService.check(bundle) == .damaged)
            await #expect(throws: DataSourceBackupService.BundleError.damaged) {
                try await DataSourceBackupService.restore(session: session, from: bundle, presenter: nil)
            }
        }
    }

    /// Another program can drop it while the window is open.
    @Test func aChosenCollectionThatIsGoneIsNamed() async throws {
        try await inFolder { folder in
            let bundle = folder.appendingPathComponent("shop"), session = BundleTestConnection(documents: [.object([("a", .int(1))])]).session(kind: .document)
            let there = try await session.connection.listCollections().map(\.name)
            try await DataSourceBackupService.backup(session: session, collections: there + ["gone"], to: bundle, createdAt: "")
            let details = try #require(DataSourceBackupService.details(of: bundle))
            #expect(details.missing.map(\.name) == ["gone"] && details.state == .incomplete && details.objects == there.count)
        }
    }

    /// The result of a check is kept with the file it was made of.
    @Test func aBackupWrittenAgainIsNotTheCheckedOne() async throws {
        try await inFolder { folder in
            let script = folder.appendingPathComponent("shop.sql"), bundle = folder.appendingPathComponent("users")
            try Data("-- BerryDB backup — shop\n".utf8).write(to: script)
            let session = BundleTestConnection(documents: [.object([("a", .int(1))])]).session(kind: .document)
            try await DataSourceBackupService.backup(session: session, to: bundle, createdAt: "")
            let checked = BackupsFolder.list(in: folder)
            #expect(checked.count == 2 && Set(BackupsFolder.list(in: folder)) == Set(checked))

            try Data("-- BerryDB backup — shop\nSELECT 1;\n".utf8).write(to: script)
            let parts = try FileManager.default.contentsOfDirectory(at: bundle, includingPropertiesForKeys: nil)
            let part = try #require(parts.first { $0.lastPathComponent.contains(".ndjson") })
            try Data("{}\n{}\n".utf8).write(to: part)
            let now = BackupsFolder.list(in: folder)
            #expect(Set(now.map(\.id)) == Set(checked.map(\.id)))
            #expect(Set(now).isDisjoint(with: checked))
        }
    }

    /// A file without a checksum does not get the sign of a checked one.
    @Test func eachFindingHasItsOwnSign() {
        #expect(Set([BackupCheck.Finding.whole, .notRecorded, .damaged].map(checkSymbol)).count == 3)
    }

    @Test func aBundleOfAnEarlierVersionIsNotCalledBroken() async throws {
        try await inFolder { bundle in
            let manifest = #"{"kind": "document", "driver": "MongoDB", "createdAt": "", "collections": [{"name": "users"}]}"#
            try Data(manifest.utf8).write(to: bundle.appendingPathComponent("manifest.json"))
            try Data("{}\n".utf8).write(to: bundle.appendingPathComponent("users.ndjson"))
            #expect(try await DataSourceBackupService.check(bundle) == .notRecorded)
            let details = try #require(DataSourceBackupService.details(of: bundle))
            #expect(details.server == "MongoDB" && details.database == nil && details.state == .unknown && details.objects == 1)
        }
    }
}

@MainActor
@Suite("Pictures of the list of backups", .enabled(if: ViewSnapshot.folder != nil))
struct BackupListPictures {
    @Test func list() async throws {
        try await UnsavedWorkFixture.with { fixture in
            func file(_ name: String, _ change: (inout BackupDetails) -> Void) -> BackupFile {
                var file = BackupFile(url: URL(fileURLWithPath: "/tmp/\(name)"), modified: Date(timeIntervalSince1970: 1_798_308_300), isBundle: false)
                file.size = 48_300_000
                change(&file.details)
                return file
            }
            let whole = file("shop 2026-12-26 18.05.sql.gz") {
                ($0.server, $0.database, $0.objects) = ("MySQL 8.4.13", "shop", 42)
                ($0.hasStructure, $0.hasData, $0.state, $0.isOneMoment) = (true, true, .complete, true)
                $0.withoutTransactions = ["notes"]
            }
            let partial = file("shop 2026-12-25 09.12.sql") {
                ($0.server, $0.database, $0.objects) = ("PostgreSQL 16.4", "shop", 7)
                ($0.hasStructure, $0.state, $0.isOneMoment, $0.missingCount) = (true, .incomplete, false, 30)
                $0.missing = [
                    .init(name: "foreign server archive", reason: leftOutReason(.init(kind: "", name: "", reason: .mayHoldSecret))),
                    .init(name: "aggregate median", reason: leftOutReason(.init(kind: "", name: "", reason: .notSupported))),
                ]
            }
            let old = file("shop.sql") { _ in }
            for width in [320.0, 560.0] {
                try await ViewSnapshot.write(
                    "backups-\(Int(width))-none", size: CGSize(width: width, height: 380),
                    BackupManagerView(viewModel: fixture.workspace, onClose: {}, refreshes: false)
                )
            }
            fixture.workspace.backupFiles = [whole, partial, old]
            for width in [560.0, 980.0] {
                for (name, selected) in [("whole", whole), ("partial", partial), ("old", old)] {
                    try await ViewSnapshot.write(
                        "backups-\(Int(width))-\(name)", size: CGSize(width: width, height: 380),
                        BackupManagerView(viewModel: fixture.workspace, onClose: {}, selection: selected.id, refreshes: false)
                    )
                }
            }
        }
    }
}
