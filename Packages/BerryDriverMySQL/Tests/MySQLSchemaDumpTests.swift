import Testing

@testable import BerryDriverMySQL

@Suite("MySQL backup definitions")
struct MySQLSchemaDumpTests {
    @Test(arguments: [("InnoDB", false), ("FEDERATED", true), ("CONNECT", true), ("Spider", true), (nil, false)] as [(String?, Bool)])
    func tablesOfAnotherServerAreNamedOnly(engine: String?, isNamedOnly: Bool) {
        #expect(MySQLIntrospector.mayHoldPassword(engine: engine) == isNamedOnly)
    }

    /// A restore that stops early knows by the first statement that there is
    /// something to put back.
    @Test func openingStartsWithWhatIsKept() {
        for ansiQuotes in [true, false] {
            let opening = MySQLIntrospector.opening(ansiQuotes: ansiQuotes)
            #expect(opening.first?.contains("@@SESSION") == true)
            #expect(!opening.dropFirst().contains { $0.contains("@@SESSION") })
        }
    }
}
