import Testing

@testable import BerryDriverKit

@Suite("Connection protection")
struct ConnectionProtectionTests {
    @Test(arguments: [
        ("  Customer   Test ", "Customer Test"), ("a\nb", "a b"), ("Đà Nẵng", "Đà Nẵng"),
        ("0123456789012345678901234567", "012345678901234567890123"),
    ])
    func aCustomNameIsOneShortLine(typed: String, name: String) {
        #expect(EnvironmentLabel.customName(typed) == name)
    }

    @Test(arguments: ["", "  ", "\n"])
    func aCustomNameOfSpacesIsNone(typed: String) {
        #expect(EnvironmentLabel.customName(typed) == nil)
    }

    @Test func onlyProductionStaysWhenTheSavedLabelChanges() {
        let production = ConnectionProtection(label: .production), staging = ConnectionProtection(label: .staging)
        #expect(staging.tightened(by: production) == production)
        #expect(production.tightened(by: staging) == production)
        #expect(production.tightened(by: ConnectionProtection()) == production)
        #expect(staging.tightened(by: ConnectionProtection(label: .development)).label == .development)
        #expect(staging.tightened(by: ConnectionProtection()).label == nil)
    }

    /// Nil is the default level.
    @Test(arguments: [
        (.never, nil, nil), (nil, .never, nil), (nil, .destructive, .destructive), (.destructive, nil, .destructive),
        (.never, .everyWrite, .everyWrite), (.everyWrite, .never, .everyWrite), (.everyWrite, nil, .everyWrite),
        (.never, .never, .never), (nil, nil, nil),
    ] as [(WriteConfirmation?, WriteConfirmation?, WriteConfirmation?)])
    func theStricterLevelStays(open: WriteConfirmation?, saved: WriteConfirmation?, kept: WriteConfirmation?) {
        let tightened = ConnectionProtection(confirmation: open).tightened(by: ConnectionProtection(confirmation: saved))
        #expect(tightened.chosenConfirmation == kept)
    }

    @Test func productionIsNeverBelowEveryWrite() {
        #expect(ConnectionProtection(label: .production, confirmation: .never).confirmation == .everyWrite)
        #expect(ConnectionProtection(confirmation: .never).confirmation == .never)
        #expect(ConnectionProtection().confirmation == .destructive)
    }
}
