import Testing

@testable import BerryUI

@MainActor
@Suite("License top-up packs")
struct LicenseTopupPacksTests {
    @Test func offersExactlyTheFiveFixedPacks() {
        #expect(LicenseView.topupPresetsCents == [499, 999, 1999, 4999, 9999])
    }

    @Test func formatsPricesWithTwoDecimals() {
        #expect(LicenseView.topupPresetsCents.map(LicenseView.formattedUSD)
            == ["$4.99", "$9.99", "$19.99", "$49.99", "$99.99"])
        #expect(LicenseView.formattedUSD(500) == "$5.00")
    }
}
