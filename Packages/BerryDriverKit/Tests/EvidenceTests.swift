import BerryDriverKit
import Foundation
import Testing

/// Evidence is kept beside a number, and a later version of the app can have
/// written it.
struct EvidenceTests {
    private static let start = Date(timeIntervalSince1970: 1_796_116_320), end = start.addingTimeInterval(1_680)

    private static func stored(_ json: String) throws -> Evidence {
        try JSONDecoder().decode(Evidence.self, from: Data(json.utf8))
    }

    @Test func whatIsKnownIsKept() throws {
        let sources: [Evidence.Source?] = [
            nil, .statistics(.refreshed(Self.start)), .statistics(.aboutSixHours), .statistics(.notGiven), .statistics(.approximate),
            .tableCount, .emptyStorage, .query, .storedSize(nil), .storedSize(.notGiven), .catalog, .counters(since: Self.start),
            .counters(since: nil), .names, .definitionText, .unknown,
        ]
        let reasons: [Evidence.Reason?] = [
            nil, .tookTooLong, .stopped, .stoppedByServer, .connectionLost, .cannotCompare, .serverError(code: "42501"),
            .serverError(code: nil), .missingRight("SELECT"), .overLimit(50), .rowsNotChecked,
            .rowsCheckedInPart, .tableChanged, .unknown,
        ]
        let all = sources.map { Evidence(count: .estimate, source: $0, isKeptForADay: true, refreshCommand: "ANALYZE") }
            + reasons.map { Evidence(count: .atLeast, source: .query, readAt: Self.end, readFrom: Self.start, rowsRead: 12, reason: $0) }
            + [Evidence.SampleKind.pages, .pagesUncommitted, .spreadByKey, .firstAndLast, .first, .unknown].map {
                Evidence(count: .sample, source: .query, readAt: Self.end, rowsRead: 50_000, sampleKind: $0)
            }
        let kept = try JSONDecoder().decode([Evidence].self, from: JSONEncoder().encode(all))
        #expect(kept == all)
    }

    /// The names are what stands in the files and stores of earlier versions.
    @Test func theStoredNamesStay() throws {
        let sample = try Self.stored("""
            {"count":{"sample":{}},"source":{"query":{}},"readFrom":0,"readAt":60,"rowsRead":50000,"sampleKind":"spreadByKey",
             "reason":{"serverError":{"code":"57014"}},"isKeptForADay":false}
            """)
        #expect(sample == Evidence(
            count: .sample, source: .query, readAt: Date(timeIntervalSinceReferenceDate: 60), readFrom: Date(timeIntervalSinceReferenceDate: 0),
            rowsRead: 50_000, sampleKind: .spreadByKey, reason: .serverError(code: "57014")
        ))
        let day = Date(timeIntervalSinceReferenceDate: 0)
        let counts: [(String, Evidence.Count)] = [
            ("exact", .exact), ("estimate", .estimate), ("atLeast", .atLeast), ("sample", .sample), ("notCounted", .notCounted),
        ]
        for (name, count) in counts {
            let stored = try Self.stored(#"{"count":{"\#(name)":{}}}"#)
            #expect(stored == Evidence(count: count), "\(name)")
        }
        let sources: [(String, Evidence.Source)] = [
            (#"{"statistics":{"_0":{"refreshed":{"_0":0}}}}"#, .statistics(.refreshed(day))),
            (#"{"statistics":{"_0":{"aboutSixHours":{}}}}"#, .statistics(.aboutSixHours)),
            (#"{"statistics":{"_0":{"notGiven":{}}}}"#, .statistics(.notGiven)),
            (#"{"statistics":{"_0":{"approximate":{}}}}"#, .statistics(.approximate)),
            (#"{"tableCount":{}}"#, .tableCount), (#"{"emptyStorage":{}}"#, .emptyStorage), (#"{"query":{}}"#, .query),
            (#"{"storedSize":{}}"#, .storedSize(nil)), (#"{"storedSize":{"_0":{"notGiven":{}}}}"#, .storedSize(.notGiven)),
            (#"{"catalog":{}}"#, .catalog), (#"{"counters":{}}"#, .counters(since: nil)),
            (#"{"counters":{"since":0}}"#, .counters(since: day)), (#"{"names":{}}"#, .names),
            (#"{"definitionText":{}}"#, .definitionText),
        ]
        for (text, source) in sources {
            let stored = try Self.stored(#"{"count":{"exact":{}},"source":\#(text)}"#)
            #expect(stored == Evidence(count: .exact, source: source), "\(text)")
        }
        let kinds: [(String, Evidence.SampleKind)] = [
            ("pages", .pages), ("pagesUncommitted", .pagesUncommitted), ("spreadByKey", .spreadByKey), ("firstAndLast", .firstAndLast),
            ("first", .first),
        ]
        for (name, kind) in kinds {
            let stored = try Self.stored(#"{"count":{"sample":{}},"sampleKind":"\#(name)"}"#)
            #expect(stored == Evidence(count: .sample, sampleKind: kind), "\(name)")
        }
        let reasons: [(String, Evidence.Reason)] = [
            (#"{"onlyWhenAsked":{}}"#, .onlyWhenAsked), (#"{"readsWholeTable":{}}"#, .readsWholeTable), (#"{"tookTooLong":{}}"#, .tookTooLong),
            (#"{"stopped":{}}"#, .stopped), (#"{"runsView":{}}"#, .runsView), (#"{"viewHoldsNoRows":{}}"#, .viewHoldsNoRows),
            (#"{"noStatistics":{}}"#, .noStatistics), (#"{"notGiven":{}}"#, .notGiven), (#"{"failed":{"_0":"x"}}"#, .failed("x")),
            (#"{"missingRight":{"_0":"x"}}"#, .missingRight("x")), (#"{"serverDoesNotCount":{"_0":"x"}}"#, .serverDoesNotCount("x")),
            (#"{"engineHasNone":{}}"#, .engineHasNone), (#"{"stoppedByServer":{}}"#, .stoppedByServer),
            (#"{"connectionLost":{}}"#, .connectionLost), (#"{"cannotCompare":{}}"#, .cannotCompare),
            (#"{"serverError":{}}"#, .serverError(code: nil)), (#"{"serverError":{"code":"x"}}"#, .serverError(code: "x")),
            (#"{"overLimit":{"_0":50}}"#, .overLimit(50)), (#"{"rowsNotChecked":{}}"#, .rowsNotChecked),
            (#"{"rowsCheckedInPart":{}}"#, .rowsCheckedInPart), (#"{"tableChanged":{}}"#, .tableChanged),
        ]
        for (text, reason) in reasons {
            let stored = try Self.stored(#"{"count":{"notCounted":{}},"reason":\#(text)}"#)
            #expect(stored == Evidence(count: .notCounted, reason: reason), "\(text)")
        }
    }

    @Test func anUnknownCaseOfALaterVersionKeepsTheNumber() throws {
        let read = #""readAt":60,"rowsRead":7"#, day = Date(timeIntervalSinceReferenceDate: 60)
        let source = try Self.stored(#"{"count":{"exact":{}},"source":{"replica":{"_0":3}},\#(read)}"#)
        #expect(source == Evidence(count: .exact, source: .unknown, readAt: day, rowsRead: 7))
        let age = try Self.stored(#"{"count":{"estimate":{}},"source":{"statistics":{"_0":{"thisWeek":{}}}},\#(read)}"#)
        #expect(age == Evidence(count: .estimate, source: .unknown, readAt: day, rowsRead: 7))
        let reason = try Self.stored(#"{"count":{"atLeast":{}},"source":{"query":{}},"reason":{"asleep":{}},\#(read)}"#)
        #expect(reason == Evidence(count: .atLeast, source: .query, readAt: day, rowsRead: 7, reason: .unknown))
        let kind = try Self.stored(#"{"count":{"sample":{}},"source":{"query":{}},"sampleKind":"byDay",\#(read)}"#)
        #expect(kind == Evidence(count: .sample, source: .query, readAt: day, rowsRead: 7, sampleKind: .unknown))
        // What the number is worth is not known, so nothing else is claimed.
        let count = try Self.stored(#"{"count":{"atMost":{}},"source":{"query":{}},\#(read)}"#)
        #expect(count == Evidence(count: .estimate, source: .unknown, readAt: day, rowsRead: 7))
    }

    /// With or without a value of its own, and also when it is stored in
    /// another shape than a source has today.
    @Test func aLaterSourceStillReadsAsUnknown() throws {
        for source in [#"{"serverText":{}}"#, #"{"definitionPart":{"line":3}}"#, #"{}"#, #""definitionText""#] {
            let stored = try Self.stored(#"{"count":{"estimate":{}},"source":\#(source),"readAt":60}"#)
            #expect(stored == Evidence(count: .estimate, source: .unknown, readAt: Date(timeIntervalSinceReferenceDate: 60)), "\(source)")
        }
    }

    @Test func evidenceWithoutACountIsRefused() {
        #expect(throws: DecodingError.self) { try Self.stored(#"{"source":{"query":{}}}"#) }
    }
}
