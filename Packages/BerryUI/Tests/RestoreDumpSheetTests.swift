import BerryCore
import Foundation
import os
import Testing
@testable import BerryUI

@Suite("RestoreDumpSheet Tests")
@MainActor
struct RestoreDumpSheetTests {
    @Test("Restore dump options initialize safely")
    func testRestoreDefaults() {
        let state = RestoreDumpState()
        #expect(state.cleanBeforeRestore == false)
        #expect(state.skipOwnershipAndPrivileges == true)
        #expect(state.inspectionResult == nil)
    }

    @Test("Restore dump options custom initialization and equality")
    func testCustomState() {
        let inspection = DumpInspectionResult(
            format: .postgresPlainSQL,
            estimatedSizeBytes: 2048,
            isDirectory: false,
            detectedDialectName: "PostgreSQL"
        )
        let state1 = RestoreDumpState(cleanBeforeRestore: true, inspectionResult: inspection)
        let state2 = RestoreDumpState(cleanBeforeRestore: true, inspectionResult: inspection)
        let state3 = RestoreDumpState(cleanBeforeRestore: false, inspectionResult: nil)

        #expect(state1.cleanBeforeRestore == true)
        #expect(state1.inspectionResult?.format == .postgresPlainSQL)
        #expect(state1 == state2)
        #expect(state1 != state3)
    }

    private func withFile(_ text: String, _ body: (URL) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("berry-restore-\(UUID().uuidString).sql")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        try await body(file)
    }

    /// To open it can wait for a download, during which the window has to
    /// answer.
    @Test func theFileIsNotOpenedOnTheMainThread() async throws {
        try await withFile("-- BerryDB backup — shop\n") { file in
            let wasOnMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)
            let start = try await RestoreDumpSheet.start(of: file, for: nil) { url in
                wasOnMain.withLock { $0 = Thread.isMainThread }
                return try DumpInspector.inspect(url: url)
            }
            let onMain: Bool? = wasOnMain.withLock { $0 }
            #expect(onMain == false)
            #expect(start.inspection.format == .genericSQL && start.header == .format1)
        }
    }

    /// Restore waits for the answer. A file that is too long to search in time
    /// gets the warning.
    @Test func theWarningAboutTheTimeZoneDoesNotGetLost() async throws {
        let table = "CREATE TABLE `t` (\n  `at` datetime NULL\n);\nINSERT INTO `t` VALUES (NULL);\n"
        try await withFile("-- BerryDB backup — shop\n" + table) { file in
            #expect(await RestoreDumpSheet.lacksTimeZone(file, for: .mysql, isOver: { false }) == false)
            #expect(await RestoreDumpSheet.lacksTimeZone(file, for: .mysql, isOver: { true }))
        }
    }

    @Test("RestoreDumpSheet initializes with nil sessions")
    func testSheetInit() {
        let sheet = RestoreDumpSheet(session: nil, dataSourceSession: nil, running: RunningWorkList(), onDismiss: {})
        #expect(sheet.session == nil)
        #expect(sheet.dataSourceSession == nil)
    }

    @Test("RestoreDumpSheet initializes with onSuccess callback")
    func testSheetInitWithOnSuccess() {
        var called = false
        let sheet = RestoreDumpSheet(session: nil, dataSourceSession: nil, running: RunningWorkList(), onDismiss: {}, onSuccess: { called = true })
        #expect(sheet.session == nil)
        sheet.onSuccess?()
        #expect(called == true)
    }
}
