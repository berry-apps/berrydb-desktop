import BerryDriverKit
import BerryDriverMySQL
import BerryDriverTestKit
import Foundation
import Testing

@testable import BerryCore
@testable import BerryUI

/// What the editor says and keeps when a statement cannot take the row limit.
@MainActor
@Suite("Row limit in the editor")
struct EditorRowLimitTests {
    @MainActor
    private final class Seen { var labels: [String] = [] }

    /// The connection answers every statement with five rows.
    @Test(arguments: [
        ("SELECT * FROM t", 5, 2), ("SELECT * FROM t FOR UPDATE", 2, nil), ("SELECT * FROM t LIMIT 5 FOR UPDATE", 5, nil),
    ] as [(String, Int, Int?)])
    func aStatementSentWithoutTheLimitDoesNotShowIt(_ sql: String, _ rowCount: Int, _ addedLimit: Int?) async throws {
        let document = EditorDocument(title: "Query", text: sql)
        document.autoLimit = 2
        let seen = Seen()
        let connection = PagedConnection(columns: ["a"], rows: (0..<5).map { [.int($0)] }, hold: { _ in
            await MainActor.run { seen.labels.append(document.limitLabel) }
        })
        let session = Session(
            id: UUID(), profileID: nil, isProduction: false, config: ConnectionConfig(driver: .mysql, name: "rows"),
            connection: connection, capabilities: Capabilities(), dialect: MySQLDialect(),
            driverDisplayName: "Rows", tunnel: nil, recordHistory: false
        )
        await withCheckedContinuation { done in
            document.run(.all, on: session, presenter: nil) { done.resume() }
        }
        let result = try #require(document.results.first)
        #expect(seen.labels == [addedLimit.map { "LIMIT \($0)" } ?? L("No limit added")])
        #expect(document.limitLabel == "LIMIT 2")
        #expect(result.buffer.rowCount == rowCount)
        #expect(result.buffer.isCutShort == (rowCount < 5))
        #expect(result.rowLimit == addedLimit)
    }

    @Test(arguments: ["en", "vi"])
    func theNotesOnMissingRowsAreTranslated(language: String) throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/\(language).lproj/Localizable.strings")
        let strings = try #require(NSDictionary(contentsOf: file) as? [String: String])
        let help = "The statement was sent without the automatic row limit, or"
        #expect(strings["No limit added"] != nil)
        #expect(strings.keys.contains { $0.hasPrefix(help) })
    }
}
