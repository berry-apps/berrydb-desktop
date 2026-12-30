import Foundation
import Testing

@testable import BerryDriverKit

/// The three answers for a column of a view stay apart: a source, no single
/// source, and not known.
@Suite("Columns of a view")
struct ViewColumnsTests {
    private static let total = ViewColumnStep(table: TableRef(database: "app", name: "orders"), column: "total")
    private static let read = ViewColumns(placed: [
        ("amount", .column(total)), ("twice", .noSingleColumn), ("x", .notKnown(.columnsNotResolved)),
    ])

    @Test func noSingleColumnIsNotTheSameAsNotKnown() {
        #expect(Self.read.origin(of: "amount") == .column(Self.total))
        #expect(Self.read.origin(of: "twice") == .noSingleColumn)
        #expect(Self.read.origin(of: "x") == .notKnown(.columnsNotResolved))
        #expect(Self.read.origin(of: "gone") == .notKnown(.notGiven))
        #expect(Self.read.sources.count == 2 && Self.read.sources.keys.contains("twice"))
        #expect(ViewColumns(gap: .locked).origin(of: "amount") == .notKnown(.locked))
    }

    /// `é` as one scalar and as two: one `String`, two columns of a server.
    @Test func twoColumnsThatCannotBeToldApartAreNotKnown() {
        let columns = ViewColumns(placed: [
            ("\u{e9}", .column(Self.total)), ("e\u{301}", .noSingleColumn), ("\u{e9}", .column(Self.total)), ("id", .noSingleColumn),
        ])
        #expect(columns.origin(of: "\u{e9}") == .notKnown(.notGiven))
        #expect(columns.origin(of: "id") == .noSingleColumn && columns.sources.count == 1)
    }

    @Test func whatIsStoredKeepsAllThree() throws {
        let kept = try JSONDecoder().decode(ViewColumns.self, from: JSONEncoder().encode(Self.read))
        #expect(kept == Self.read && kept.origin(of: "twice") == .noSingleColumn)
    }

    @Test func onlyWhatTheServerSaidIsExact() {
        let day = Date(timeIntervalSince1970: 1_767_225_600)
        for column in ["amount", "twice"] {
            #expect(Self.read.evidence(of: column, readAt: day) == Evidence(count: .exact, source: .catalog, readAt: day))
        }
        let inText = ViewColumns(placed: [("id", .noSingleColumn)], isFoundInText: true)
        #expect(inText.evidence(of: "id", readAt: day) == Evidence(count: .estimate, source: .definitionText, readAt: day))
        #expect(Self.read.evidence(of: "x", readAt: day) == Evidence(count: .notCounted, readAt: day, reason: .notGiven))
        let reasons: [(RoutineGap, Evidence.Reason)] = [
            (.missingRight(nil), .missingRight("SELECT")), (.missingRight("SHOW VIEW"), .missingRight("SHOW VIEW")),
            (.failed(code: "1356"), .serverError(code: "1356")), (.locked, .stoppedByServer), (.notReadYet, .stoppedByServer), (.notGiven, .notGiven), (.unknown, .unknown),
        ]
        for (gap, reason) in reasons { #expect(ViewColumns(gap: gap).evidence(of: "id", readAt: nil).reason == reason, "\(gap)") }
    }

    /// The words of an error can quote a value, so only the code is kept.
    @Test func anErrorGivesAReasonWithoutItsWords() {
        func failed(_ code: Int32?, _ change: (inout ServerErrorFields) -> Void = { _ in }) -> DriverError {
            var fields = ServerErrorFields()
            change(&fields)
            return .queryFailed(message: "no such value 'secret'", code: code, fields: fields)
        }
        #expect(ViewColumns.gap(for: failed(1142) { $0.isRefusal = true }, driver: .mysql) == .missingRight(nil))
        #expect(ViewColumns.gap(for: failed(1205), driver: .mysql) == .locked)
        #expect(ViewColumns.gap(for: failed(1205), driver: .sqlserver) == .failed(code: "1205"))
        // Rows moved while the catalog was read, as for a routine.
        #expect(ViewColumns.gap(for: failed(601), driver: .sqlserver) == .locked)
        #expect(ViewColumns.gap(for: failed(3024) { $0.isStop = true }, driver: .mysql) == .failed(code: "3024"))
        let late = failed(nil) { ($0.code, $0.isStop) = ("57014", true) }
        #expect(ViewColumns.gap(for: late, driver: .postgres) == .failed(code: "57014"))
        #expect(ViewColumns.gap(for: failed(nil) { $0.code = "XX000" }, driver: .postgres) == .failed(code: "XX000"))
        #expect(ViewColumns.gap(for: DriverError.queryFailed(message: "", code: nil), driver: .postgres) == .failed(code: nil))
        // Of these a cancel can be a limit in time, which ends the reading of
        // all views.
        for error in [DriverError.cancelled, .notConnected, .connectionLost("")] {
            #expect(ViewColumns.gap(for: error, driver: .postgres) == nil)
        }
        #expect(ViewColumns.gap(for: CancellationError(), driver: .postgres) == nil)
    }
}
