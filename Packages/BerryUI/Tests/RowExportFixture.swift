import BerryDriverKit
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// Shared by the export suites: a session on a connection that records every
/// statement it is sent, a file to export to, and one export run to its end.
@MainActor
struct RowExportFixture {
    let connection: RecordedConnection
    let session: Session
    let file = URL(fileURLWithPath: NSTemporaryDirectory() + "berry-export-\(UUID().uuidString).csv")

    init(
        driver: DriverID = .postgres, isProduction: Bool = false, recordHistory: Bool = false,
        replies: [RecordedConnection.Reply] = [], hold: (@Sendable (String) async -> Void)? = nil
    ) {
        connection = RecordedConnection(matching: .contains, replies: replies, hold: hold)
        session = Self.session(
            on: connection, driver: driver, isProduction: isProduction, recordHistory: recordHistory
        )
    }

    static func session(
        on connection: any DriverConnection, driver: DriverID = .postgres, isProduction: Bool = false,
        recordHistory: Bool = false
    ) -> Session {
        Session(
            id: UUID(), profileID: UUID(), isProduction: isProduction,
            config: ConnectionConfig(driver: driver, name: "recorded", database: "appdb"),
            connection: connection, capabilities: Capabilities(), dialect: TestSQLDialect(),
            driverDisplayName: "Recorded", tunnel: nil, recordHistory: recordHistory
        )
    }

    var fileExists: Bool { FileManager.default.fileExists(atPath: file.path) }

    func fileText() throws -> String { try String(contentsOf: file, encoding: .utf8) }

    func removeFile() { try? FileManager.default.removeItem(at: file) }

    /// Exports the rows the sheet would offer first, or the loaded ones.
    @discardableResult
    func export(
        _ source: ExportSource, everyRow: Bool? = nil, format: ExportFormat = .csv(),
        confirming: @escaping ExportRun.BilledReadConfirmation = { _ in
            Issue.record("asked about billed reads")
            return false
        }
    ) async -> ExportRun.State {
        let run = ExportRun(confirmBilledRead: confirming)
        run.start(
            source.rows(everyRow: everyRow ?? source.offersEveryRowFirst),
            to: ExportDestination(url: file, format: format)
        )
        await run.waitUntilFinished()
        return run.state
    }
}
