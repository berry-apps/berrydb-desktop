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
}
