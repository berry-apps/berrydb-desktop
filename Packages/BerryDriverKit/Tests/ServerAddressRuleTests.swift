import Testing

@testable import BerryDriverKit

@Suite("Server address rule")
struct ServerAddressRuleTests {
    @Test(arguments: [
        "localhost", "db.example.com", "my_host", "10.0.0.7", "::1", "[::1]", "fe80::1%en0", "SQL01\\SQLEXPRESS",
        "tcp:db.example", "máy-chủ.vn",
    ])
    func aNameOrAnAddressIsAllowed(host: String) {
        #expect(ServerAddressRule.allows(host))
    }

    @Test(arguments: [
        "", " ", "a b", "a\tb", "a\nb", "a\r\nb", "a\u{0}b", "a\u{85}b", "a\u{2028}b", "a\u{202E}b", "ann@db.example",
        "postgres://db.example", "db.example/shop", "db.example?x", "db.example#x",
    ])
    func anythingElseIsNot(host: String) {
        #expect(!ServerAddressRule.allows(host))
    }
}
