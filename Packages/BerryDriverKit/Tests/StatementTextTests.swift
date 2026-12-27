import Testing

@testable import BerryDriverKit

@Suite("Statements that reach the server whole")
struct StatementTextTests {
    @Test(arguments: ["", "SELECT 1", "SELECT 'Ấn 👩'\n-- 0", "\u{1}\u{2400}"])
    func aTextWithoutTheCharacterPasses(sql: String) throws {
        try StatementText.requireWhole(sql)
    }

    @Test(arguments: [
        ("\u{0}", 1, 1, 0), ("UPDATE t SET a = 1\u{0} WHERE id = 1", 1, 19, 18),
        ("-- Ấn\r\nab\u{0}\n\u{0}", 2, 3, 11), ("SELECT 1\n\u{0}", 2, 1, 9),
    ] as [(String, Int, Int, Int)])
    func theRefusalNamesThePlace(sql: String, line: Int, character: Int, byte: Int) throws {
        let error = #expect(throws: DriverError.self) { try StatementText.requireWhole(sql) }
        guard case .queryFailed(let message, nil, let fields)? = error else {
            Issue.record("another error: \(String(describing: error))")
            return
        }
        #expect(message.contains("U+0000"))
        #expect(message.contains("\(line)") && message.contains("\(character)"))
        #expect(fields?.place == .utf8(byte))
    }
}
