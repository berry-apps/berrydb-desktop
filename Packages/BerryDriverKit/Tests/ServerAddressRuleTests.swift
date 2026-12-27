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

    @Test(arguments: [
        ("postgres://ann:s3cret@db.example:5432/shop", "postgres://ann:••••••@db.example:5432/shop"),
        ("ann@postgres://ann:s3cret@db.example", "ann@postgres://ann:••••••@db.example"),
        ("postgres://ann:s3/c:r@et?@db.example", "postgres://ann:••••••@db.example"),
        ("redis://:s3cret@db.example", "redis://:••••••@db.example"), ("ann:s3cret@db.example", "ann:••••••@db.example"),
        ("jdbc:postgresql://db.example/shop?user=ann&password=s3@cret&ssl=true",
         "jdbc:postgresql://db.example/shop?user=ann&password=••••••&ssl=true"),
        ("jdbc:sqlserver://db.example;user=ann;Password=s3cret", "jdbc:sqlserver://db.example;user=ann;Password=••••••"),
        ("Shop: app@postgres://ann:s3cret@db.example", "Shop: app@postgres://ann:••••••@db.example"),
        ("postgres://ann:s3 x://cret@db.example", "postgres://ann:••••••@db.example"),
        ("ann:s3 x://cret@db.example", "ann:••••••@db.example"),
    ])
    func aPasswordIsNotShown(host: String, shown: String) {
        #expect(ServerAddressRule.withoutPassword(host) == shown)
    }

    @Test(arguments: [
        "db.example", "::1", "[::1]", "SQL01\\SQLEXPRESS", "https://es.example:9200", "postgres://ann@db.example:5432/shop",
        "db.example/shop", "", "Shop postgres://ann@db.example/shop", "Shop: postgres://ann@db.example/shop",
    ])
    func aHostWithoutAPasswordIsShownAsItIs(host: String) {
        #expect(ServerAddressRule.withoutPassword(host) == host)
    }

    @Test(arguments: [
        ("ann:s3cret@db.example", "ann:••••••@db.example"), ("app@ann:s3:c@ret@db.example:5432", "app@ann:••••••@db.example:5432"),
        (":s3cret@cache.example", ":••••••@cache.example"), ("ann:s3cret@db.example copy", "ann:••••••@db.example copy"),
        ("Shop: ann:s3cret@db.example", "Shop: ann:••••••@db.example"),
        ("Shop postgres://ann:s3cret@db.example/shop", "Shop postgres://ann:••••••@db.example/shop"),
    ])
    func aPasswordInANameIsNotShown(name: String, shown: String) {
        #expect(ServerAddressRule.nameWithoutPassword(name) == shown)
    }

    @Test(arguments: [
        "", "Shop", "Shop: ann@db.example", "ann@db.example:5432", "ann@fe80::1%en0", "ann:@db.example", "localhost:9200 @home",
        "Shop postgres://ann@db.example/shop",
    ])
    func aNameWithoutAPasswordIsShownAsItIs(name: String) {
        #expect(ServerAddressRule.nameWithoutPassword(name) == name)
    }

    /// The sidebar asks for each row. With time that grows with the square of
    /// the length, this text takes most of a minute and not a part of a second.
    @Test func aLongTextIsReadInOneGo() {
        let text = "a?" + String(repeating: "pass", count: 40_000)
        let start = ContinuousClock.now
        #expect(ServerAddressRule.withoutPassword(text) == text)
        #expect(ContinuousClock.now - start < .seconds(10))
    }
}
