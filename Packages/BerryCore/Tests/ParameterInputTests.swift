import BerryDriverKit
import Testing

@testable import BerryCore

@Suite("What is filled in for a parameter")
struct ParameterInputTests {
    private func value(_ type: ParameterType, _ text: String?, _ driver: DriverID = .postgres) throws -> SQLParameter {
        try ParameterInput(type: type, text: text).value(for: driver)
    }

    @Test func nothingAnEmptyTextAndNullAreThreeThings() throws {
        #expect(throws: ParameterInput.Problem.missing) { try value(.text, nil) }
        #expect(try value(.text, "") == .text(""))
        #expect(try ParameterInput(isNull: true).value(for: .postgres) == .null)
        #expect(try ParameterInput(type: .integer, text: "x", isNull: true).value(for: .postgres) == .null)
        #expect(throws: ParameterInput.Problem.missing) { try value(.integer, " ") }
    }

    @Test func aTextIsTakenAsItIs() throws {
        #expect(try value(.text, " O'Brien; -- ") == .text(" O'Brien; -- "))
    }

    @Test func aValueThatFitsItsTypeIsTaken() throws {
        #expect(try value(.integer, " -42 ") == .int(-42))
        #expect(try value(.decimal, "1234.50") == .text("1234.50"))
        #expect(try value(.decimal, "-.5") == .text("-.5"))
        #expect(try value(.boolean, "true") == .bool(true))
        #expect(try value(.date, "2024-02-29") == .text("2024-02-29"))
        #expect(try value(.timestamp, "2026-12-31 23:59") == .text("2026-12-31 23:59"))
        #expect(try value(.timestamp, "2026-12-31T23:59:58.123456+07:00") == .text("2026-12-31T23:59:58.123456+07:00"))
    }

    @Test(arguments: [
        (ParameterType.integer, "1.5"), (.integer, "9223372036854775808"), (.integer, "1; DROP TABLE t"),
        (.decimal, "1,5"), (.decimal, "1e5"), (.decimal, "."), (.decimal, "NaN"), (.decimal, String(repeating: "9", count: 39)),
        (.boolean, "1"), (.date, "2026-02-30"), (.date, "31/12/2026"), (.date, "2026-13-01"),
        (.timestamp, "2026-12-31"), (.timestamp, "2026-12-31 24:00"), (.timestamp, "2026-02-30 10:00"),
        (.timestamp, "2026-12-31 10:00:61"),
    ])
    func aValueThatDoesNotFitIsRefused(type: ParameterType, text: String) {
        #expect(throws: ParameterInput.Problem.doesNotFit(type)) { try value(type, text) }
    }

    /// Keyboards for Arabic, Hindi and Japanese type such digits. No engine
    /// reads them as a number.
    @Test(arguments: [
        (ParameterType.integer, "１２"), (.decimal, "１２.5"), (.decimal, "٣"), (.date, "２０２６-12-31"), (.date, "2026-12-३१"),
        (.timestamp, "2026-12-31 １０:00"), (.timestamp, "2026-12-31 10:００"), (.timestamp, "2026-12-31 10:00:0٣"),
    ])
    func aDigitOutsideASCIIDoesNotFit(type: ParameterType, text: String) {
        #expect(throws: ParameterInput.Problem.doesNotFit(type)) { try value(type, text) }
    }

    @Test func mySQLTakesNoOffset() {
        #expect(throws: ParameterInput.Problem.offset) { try value(.timestamp, "2026-12-31 10:00Z", .mysql) }
    }
}
