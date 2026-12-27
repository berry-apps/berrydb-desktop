import Testing

@testable import BerryDriverKit

@Suite("Numbers of a server")
struct ServerNumberTests {
    @Test func aWholeNumberLosesOnlyItsFraction() {
        #expect(Int(wholePartOf: 41.9) == 41)
        #expect(Int(wholePartOf: -41.9) == -41)
        #expect(Int64(wholePartOf: -9_223_372_036_854_775_808) == .min)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, 1e300, 9_223_372_036_854_775_808])
    func aNumberOutOfRangeIsNoWholeNumber(number: Double) {
        #expect(Int(wholePartOf: number) == nil)
        #expect(Int64(wholePartOf: number) == nil)
    }

    @Test func aSumStaysWithinItsType() {
        #expect(2.addingWithinRange(3) == 5)
        #expect(Int.max.addingWithinRange(1) == .max)
        #expect(Int.min.addingWithinRange(-1) == .min)
    }

    @Test func secondsAreADurationUpToALimit() {
        #expect(Duration(serverSeconds: 12.5) == .seconds(12.5))
        #expect(Duration(serverSeconds: -1) == .seconds(-1))
        for seconds in [Double.nan, .infinity, -.infinity, 1e19, -1e300] {
            #expect(Duration(serverSeconds: seconds) == nil, "\(seconds)")
        }
    }
}
