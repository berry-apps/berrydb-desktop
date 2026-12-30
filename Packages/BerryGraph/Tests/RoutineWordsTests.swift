import BerryDriverKit
import Foundation
import Testing

@testable import BerryGraph

@Suite("Words about routines")
struct RoutineWordsTests {
    private static let gaps: [RoutineGap] = [
        .missingRight("VIEW DEFINITION"), .missingRight(nil), .encrypted, .tooLong(bytes: 2_097_152), .notGiven, .notReadYet, .locked,
        .notSupported, .failed(code: "208"), .failed(code: nil), .otherLanguage("plpython3u"), .notKept, .notMasked,
        .outsideScope([]), .outsideScope(["app", "ops"]),
        .partOfExtension("postgis"), .runTimeStatement, .columnsNotResolved, .dependsOnCaller("orders"),
        .callsUnread(RoutineMergeTests.routine("close_day")), .unknown,
    ]
    private static let outcomes: [RoutineReadingOutcome] = [
        .read(isComplete: false), .noConnection, .failed(.connectionFailed), .failed(.permissionDenied), .failed(.timeout),
        .failed(.storeWriteFailed), .failed(.introspectionFailed),
    ]

    private static func all(_ speech: FindingWords.Speech) -> [String] {
        var words = gaps.map { RoutineWords.reason($0, spoken: speech) }
        words += gaps.map { RoutineWords.listReason($0, spoken: speech) }
        words += outcomes.compactMap { RoutineWords.notice($0, spoken: speech) }
        words += [RoutineChange.Kind.added, .nowListed, .changed, .noLongerListed, .removed].map { RoutineWords.change($0, spoken: speech) }
        words += [
            RoutineWords.withoutDetails(3, spoken: speech), RoutineWords.viewReadFromText(spoken: speech), RoutineWords.formerName(spoken: speech),
            RoutineWords.maskedText(spoken: speech),
        ]
        return words
    }

    /// A key that is not found is shown as it is, in English.
    @Test func everySentenceIsTranslated() {
        let english = Self.all(.init(.english)), vietnamese = Self.all(.init(folder: "vi", locale: Locale(identifier: "vi_VN")))
        #expect(english.count == vietnamese.count && english.count > gapCount)
        for (one, other) in zip(english, vietnamese) { #expect(one != other, "\(one)") }
    }

    private var gapCount: Int { Self.gaps.count * 2 }

    @Test func aSentenceNamesWhatIsMissing() {
        #expect(RoutineWords.reason(.missingRight("TRIGGER"), in: .english) == "The account lacks the right TRIGGER.")
        #expect(RoutineWords.reason(.tooLong(bytes: 2_097_152), in: .english) == "Its text is too long to be read: 2,097,152 bytes.")
        #expect(RoutineWords.withoutDetails(1_800, in: .english) == "Details not read yet: 1,800")
        #expect(RoutineWords.reason(.outsideScope(["app", "ops"]), in: .english) == "Schemas that were not read: app, ops")
        #expect(RoutineWords.notice(.read(isComplete: true), in: .english) == nil)
        // A database in memory has no server.
        #expect(RoutineWords.notice(.noConnection, in: .english)?.contains("server") == false)
    }

    /// The account can see less than before, and the routine is still there.
    @Test func oneThatIsNotListedIsNotCalledRemoved() {
        #expect(RoutineWords.change(.noLongerListed, in: .english) == "No longer listed")
        #expect(!RoutineWords.change(.nowListed, in: .english).lowercased().contains("added"))
    }
}
