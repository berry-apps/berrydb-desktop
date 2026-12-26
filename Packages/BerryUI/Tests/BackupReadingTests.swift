import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import Foundation
import SwiftUI
import Testing

@testable import BerryUI

@MainActor
@Suite("Reading of a backup in the New Backup sheet")
struct BackupReadingTests {
    private static let consistent = BackupReading()

    @Test func aBackupStartsOnlyOnceItsReadingIsKnown() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(fixture.workspace.session)
            let model = BackupReadingModel()
            #expect(model.way == nil)
            await model.check(session)
            #expect(model.state == .known(BackupReading(blocksWriters: true)))
            guard case .ownConnection(let promised)? = model.way else { return #expect(Bool(false), "no way") }
            #expect(promised == BackupReading(blocksWriters: true))
            #expect(!model.hasOpenTransaction)
        }
    }

    /// The user chooses the open connection, and only while it has no
    /// transaction.
    @Test func aRefusedConnectionLeavesAChoice() async throws {
        try await UnsavedWorkFixture.with { fixture in
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(fixture.workspace.session)
            let model = BackupReadingModel()
            await model.check(session) { _ in throw BackupConnectionError.refused(DriverError.connectionFailed("too many clients")) }
            guard case .refused(let reason) = model.state else { return #expect(Bool(false), "not refused") }
            #expect(reason.contains("too many clients"))
            #expect(model.way == nil)
            model.usesOpenConnection = true
            guard case .openConnection? = model.way else { return #expect(Bool(false), "no way") }

            #expect(await fixture.workspace.transaction.begin(session: session))
            await model.check(session) { _ in throw BackupConnectionError.privateDatabase }
            #expect(model.hasOpenTransaction)
            #expect(model.way == nil)
        }
    }

    @Test func aPromiseThatNoLongerHoldsIsShown() {
        let model = BackupReadingModel()
        model.state = .known(Self.consistent)
        let less = BackupReading(oneByOne: .snapshotIsolationOff)
        #expect(model.take(BackupConnectionError.changed(less)))
        #expect(model.state == .known(less))
        #expect(!model.take(CocoaError(.fileWriteOutOfSpace)))
    }

    @Test func eachReadingSaysWhy() {
        let reasons: [BackupReading.OneByOne?] = [
            nil, .snapshotIsolationOff, .memoryOptimizedTables, .shortTransactions, .refused("no"), .openConnection,
        ]
        #expect(Set(reasons.map { BackupReadingText.reason(BackupReading(oneByOne: $0)) }).count == reasons.count)
        let notes = BackupReadingText.notes(BackupReading(withoutTransactions: ["notes", "log"], blocksWriters: true, holdsTables: true))
        #expect(notes.count == 3 && notes[0].contains("notes, log"))
        // Only a snapshot keeps old rows, and only where others can write.
        #expect(BackupReadingText.notes(BackupReading(holdsTables: true)).count == 2)
        #expect(BackupReadingText.notes(BackupReading(oneByOne: .openConnection)).isEmpty)
    }

    /// The restore window says what the file does.
    @Test func theRestoreWindowNamesTheMoment() {
        func header(_ consistency: BackupFileHeader.Consistency) -> BackupFileHeader {
            .format2(.init(engine: .postgres, server: "16", consistency: consistency))
        }
        #expect(RestoreDumpSheet.moment(of: header(.snapshot)) == L("All tables from the same moment"))
        #expect(RestoreDumpSheet.moment(of: header(.none)) == L("Tables were read one after another"))
        #expect(RestoreDumpSheet.moment(of: .format1) == L("Not recorded"))
    }
}

@MainActor
@Suite("Pictures of the backup sheets", .enabled(if: ViewSnapshot.folder != nil))
struct BackupPictures {
    @Test func newBackup() async throws {
        try await UnsavedWorkFixture.with { fixture in
            let workspace = fixture.workspace
            try await fixture.connect(try await fixture.profile("shop"))
            let session = try #require(workspace.session)
            @MainActor func sheet(_ state: BackupReadingModel.State, openTransaction: Bool = false) -> BackupSheet {
                let model = BackupReadingModel()
                (model.state, model.hasOpenTransaction) = (state, openTransaction)
                return BackupSheet(
                    session: session, objects: workspace.objects, location: BackupLocation(url: fixture.folder),
                    locations: BackupLocations(key: "pictures"), running: workspace.runningWork,
                    reading: model, onCreated: {}, onCancel: {}
                )
            }
            let size = CGSize(width: 500, height: 600)
            try await ViewSnapshot.write("new-backup", size: size, sheet(.known(BackupReading(holdsTables: true))))
            try await ViewSnapshot.write(
                "new-backup-notes", size: size,
                sheet(.known(BackupReading(withoutTransactions: ["notes", "log"], blocksWriters: true)), openTransaction: true)
            )
            try await ViewSnapshot.write("new-backup-one-by-one", size: size, sheet(.known(BackupReading(oneByOne: .snapshotIsolationOff))))
            try await ViewSnapshot.write(
                "new-backup-refused", size: size, sheet(.refused("Connection failed: sorry, too many clients already"))
            )
            try await ViewSnapshot.write("new-backup-incomplete", size: size, IncompleteBackupView(missing: [
                .init(name: "users, " + RefusedSetting.shardKey.name, reason: RefusedSetting.shardKey.reason),
                .init(name: L("Documents of \("salaries")"), reason: "Query failed: not authorized on shop to execute command"),
            ], onDone: {}))
            try await ViewSnapshot.write(
                "new-backup-other-name", size: CGSize(width: 500, height: 200),
                IncompleteBackupView(missing: [], otherName: "shop 2026-12-26 18.05 2.sql.gz", onDone: {})
            )
        }
    }
}
