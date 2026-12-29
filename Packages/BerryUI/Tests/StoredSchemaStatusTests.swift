import BerryDriverKit
import BerryDriverSQLite
import BerryStore
import Foundation
import SwiftUI
import Testing

@testable import BerryGraph
@testable import BerryUI

extension StoredSchemaPanel {
    static func showing(
        _ connection: StoredSchemaStatus.Connection = .saved(hasSchemas: true), checked: Date? = nil, objects: Int = 0,
        error: HarvestErrorCode? = nil, hint: String? = nil, isReading: Bool = false, rulesFrom: Date? = nil,
        routinesFrom: Date? = nil
    ) -> StoredSchemaPanel {
        StoredSchemaPanel(status: StoredSchemaStatus(connection: connection, state: GraphReader.State(
            checkedAt: checked, changedAt: checked, revision: 1, stale: false, objectCount: objects, detailedCount: objects,
            selectedSchemas: nil, hint: hint, lastErrorCode: error?.rawValue, rulesFrom: rulesFrom, routinesFrom: routinesFrom
        ), isReading: isReading))
    }

    static var checked: StoredSchemaPanel { showing(checked: Date(timeIntervalSince1970: 1_797_000_000), objects: 3) }
}

@Suite("What a screen says about the stored schema")
struct StoredSchemaStatusTests {
    private static let day = Date(timeIntervalSince1970: 1_797_000_000)

    private func status(_ panel: StoredSchemaPanel) -> StoredSchemaStatus { panel.status }

    @Test func anEmptyDatabaseIsNotShownAsASuccess() {
        #expect(status(.showing(checked: Self.day)).symbol == "tablecells")
        #expect(status(.checked).symbol == "checkmark.circle")
    }

    @Test func eachSituationHasItsOwnWordsAndOnlyActionsThatCanSucceed() {
        let day = Self.day
        let all: [(StoredSchemaPanel, StoredSchemaStatus.Situation, [StoredSchemaStatus.Action])] = [
            (.showing(), .neverRead, [.read]),
            (.showing(isReading: true), .reading, []),
            (.showing(checked: day), .current, []),
            (.showing(error: .timeout), .stopped(.timeout), [.read]),
            (.showing(checked: day, objects: 30_000, hint: "selectSchemas"), .tooManyTables, [.chooseSchemas]),
            (.showing(.production), .production, []),
            (.showing(.unsaved), .unsaved, []),
            (.showing(.otherDatabase), .otherDatabase, []),
            (.showing(.notCovered), .notCovered, []),
            (.showing(.notOpen), .notConnected, []),
        ]
        for (panel, situation, actions) in all {
            #expect(panel.status.situation == situation && panel.status.actions == actions)
        }
        #expect(Set(all.map(\.0.status.title)).count == all.count)
        #expect(Set(all.map(\.0.status.explanation)).count == all.count)
        #expect(Set(all.map(\.0.status.line)).count == all.count)
    }

    @Test func aStoredCopyIsShownWithItsAgeAndTheReasonItIsNotNewer() {
        let age = "Last read on \(Self.day.formatted(date: .abbreviated, time: .shortened))."
        let reasons = [HarvestErrorCode.connectionFailed, .permissionDenied, .timeout].map { code in
            let line = StoredSchemaPanel.showing(checked: Self.day, objects: 3, error: code).status.line
            #expect(line.hasPrefix(age))
            return line
        }
        #expect(Set(reasons).count == 3)
        #expect(StoredSchemaPanel.showing(objects: 3, error: .timeout).status.line.hasPrefix("The schema was read only in part: "))
        #expect(StoredSchemaPanel.showing(checked: Self.day, isReading: true).status.line.hasSuffix(age))
        let production = StoredSchemaPanel.showing(.production, checked: Self.day, objects: 3).status
        #expect(production.line.hasPrefix(age) && production.actions == [.deleteCopy])
        // Also where the copy of an empty database leaves nothing to show.
        #expect(StoredSchemaPanel.showing(.production, checked: Self.day).status.detail.hasPrefix(age))
        #expect(StoredSchemaPanel.showing(.production).status.detail == production.explanation)
        // There is no schema to choose on an engine without schemas.
        #expect(StoredSchemaPanel.showing(.saved(hasSchemas: false), checked: Self.day, hint: "selectSchemas").status.situation == .current)
    }
}

/// Serialized: it registers `SQLiteDriver` in the shared `DriverRegistry`.
@MainActor
@Suite("Stored schema of the open connection", .serialized)
struct StoredSchemaSessionTests {
    private func path(_ tag: String) -> String { NSTemporaryDirectory() + "berry-\(tag)-\(UUID().uuidString).sqlite" }

    private func makeProfile(envColor: String? = nil) -> ConnectionProfile {
        DriverRegistry.register(SQLiteDriver.self)
        let file = path("db")
        FileManager.default.createFile(atPath: file, contents: nil)
        return ConnectionProfile(driverID: "sqlite", name: "shop", envColor: envColor, filePath: file)
    }

    @Test func aFailedReadKeepsTheCopyAndSaysWhy() async throws {
        let vm = try WorkspaceViewModel(storePath: path("store"))
        #expect(vm.schemaStatus.situation == .notConnected)
        await vm.connect(profile: makeProfile())
        let session = try #require(vm.session)
        for try await _ in session.connection.execute("CREATE TABLE customers (id INTEGER PRIMARY KEY)") {}
        await vm.harvestGraphNow()
        #expect(vm.schemaStatus.situation == .current && vm.schemaStatus.objectCount == 1)

        let reading = try await vm.metadataConnections.connection(for: session)
        await reading.close()
        await vm.harvestGraphNow()
        guard case .stopped = vm.schemaStatus.situation else { Issue.record("\(vm.schemaStatus)"); return }
        #expect(vm.schemaStatus.checkedAt != nil)
        #expect(await vm.graphObjects().map(\.name) == ["customers"])

        await vm.harvestGraphNow()
        #expect(vm.schemaStatus.situation == .current)
        vm.disconnect()
        #expect(vm.schemaStatus.situation == .notConnected)
    }

    @Test func aWindowWithoutAConnectionSaysSo() throws {
        let vm = try WorkspaceViewModel(storePath: path("store"))
        #expect(vm.schemaStatus.title == L("No connection"))
        #expect(vm.schemaStatus.explanation == L("Open a connection to use this screen."))
    }

    @Test func aConnectionMarkedAsProductionOffersToDeleteItsCopy() async throws {
        let vm = try WorkspaceViewModel(storePath: path("store"))
        var profile = makeProfile()
        await vm.connect(profile: profile)
        for try await _ in try #require(vm.session).connection.execute("CREATE TABLE customers (id INTEGER PRIMARY KEY)") {}
        await vm.harvestGraphNow()
        let read = try #require(vm.schemaStatus.checkedAt)
        vm.disconnect()

        profile.envColor = "production"
        await vm.connect(profile: profile)
        await vm.harvestGraphNow()
        #expect(vm.schemaStatus.situation == .production && vm.schemaStatus.checkedAt == read)
        #expect(vm.schemaStatus.actions == [.deleteCopy])

        await vm.deleteStoredSchema()
        #expect(!vm.schemaStatus.hasCopy && vm.schemaStatus.actions.isEmpty)
        #expect(await vm.graphObjects().isEmpty)
        #expect(try await vm.timelineSnapshots().isEmpty)
        vm.disconnect()
    }

    @Test func aFileOpenedWithoutSavingItSaysSo() async throws {
        let vm = try WorkspaceViewModel(storePath: path("store"))
        await vm.openSQLiteFile(at: URL(fileURLWithPath: try #require(makeProfile().filePath)))
        #expect(vm.schemaStatus.situation == .unsaved)
        vm.disconnect()
    }
}

/// Every situation in every screen, for a person to look at.
@MainActor
@Suite("Stored schema pictures", .enabled(if: ViewSnapshot.folder != nil), .serialized)
struct StoredSchemaPictures {
    @Test func everySituationInEveryScreen() async throws {
        let day = Date(timeIntervalSince1970: 1_797_000_000)
        let empty: [(String, StoredSchemaPanel)] = [
            ("never", .showing()), ("reading", .showing(isReading: true)), ("no-tables", .showing(checked: day)),
            ("failed", .showing(error: .permissionDenied)), ("production", .showing(.production)), ("unsaved", .showing(.unsaved)),
            ("other-database", .showing(.otherDatabase)),
            ("not-covered", .showing(.notCovered)), ("not-connected", .showing(.notOpen)),
        ]
        let copy: [(String, StoredSchemaPanel)] = [
            ("checked", .checked), ("reading-again", .showing(checked: day, objects: 3, isReading: true)),
            ("lost", .showing(checked: day, objects: 3, error: .connectionFailed)),
            ("timeout-in-part", .showing(objects: 3, error: .timeout)),
            ("too-many", .showing(checked: day, objects: 30_000, hint: "selectSchemas")),
            ("production-copy", .showing(.production, checked: day, objects: 3)),
        ]
        for (name, panel) in empty + copy {
            let hasCopy = panel.status.hasCopy && name != "no-tables"
            for (suffix, width) in [("", 760.0), ("-narrow", 460.0)] {
                let size = CGSize(width: width, height: 360)
                try await ViewSnapshot.write("schema-graph-\(name)\(suffix)", size: size, settle: .milliseconds(250), GraphExplorerView(
                    schema: panel, objects: {
                        hasCopy ? [GraphObject(id: "table:.a", name: "customers", database: nil, isView: false, title: "customers")] : []
                    }, overview: { _ in nil }, simulateImpact: { _ in nil }, onReveal: { _ in }, onClose: {}
                ))
                guard suffix.isEmpty || name == "production-copy" else { continue }
                let marks = [SchemaChangeRecord(
                    id: 1, profileID: UUID(), at: day, added: 3, changed: 0, removed: 0, relationsAdded: 0, relationsRemoved: 0
                )]
                try await ViewSnapshot.write("schema-history-\(name)\(suffix)", size: size, settle: .milliseconds(250), TimeMachineView(
                    schema: panel, marks: { _ in hasCopy ? marks : [] }, entries: { _, _, _ in ([], nil) }, reveal: { _ in nil }, onClose: {}
                ))
                try await ViewSnapshot.write("schema-insights-\(name)\(suffix)", size: size, settle: .milliseconds(250), FindingsView(
                    model: FindingsModel(), schema: panel, key: 0,
                    load: { _ in hasCopy ? FoundThings.report([FoundThings.withoutKey("a")]) : nil },
                    loadQueries: { InsightsReport(insights: [], workloadSkipped: nil, queries: 0, queriesRead: 0) }, onReveal: { _ in },
                    onOpenSQL: { _ in }, onDismissQuery: { _ in }, onBringBackQuery: { _ in }, onClose: {}
                ))
            }
        }
    }
}
