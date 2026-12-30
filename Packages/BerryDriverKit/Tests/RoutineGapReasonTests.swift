import BerryDriverKit
import Testing

@Suite("Why the server did not answer about a routine")
struct RoutineGapReasonTests {
    private static func failed(
        _ code: Int32? = nil, _ letters: String? = nil, isStop: Bool = false, isRefusal: Bool = false
    ) -> DriverError {
        var fields = ServerErrorFields()
        fields.code = letters
        fields.isStop = isStop
        fields.isRefusal = isRefusal
        return .queryFailed(message: "sekret_name", code: code, fields: fields)
    }

    @Test(arguments: [
        (DriverID.sqlserver, failed(1222, isStop: true), .locked),
        (.sqlserver, failed(601), .locked),
        // The victim of a deadlock, and no wait that ended.
        (.sqlserver, failed(1205), .failed(code: "1205")),
        (.mysql, failed(1205, isStop: true), .locked),
        (.mysql, failed(1222), .failed(code: "1222")),
        (.mysql, failed(3024, isStop: true), .notReadYet),
        (.mysql, failed(1969, isStop: true), .notReadYet),
        (.postgres, failed(nil, "55P03", isStop: true), .locked),
        (.postgres, failed(nil, "57014", isStop: true), .notReadYet),
        (.postgres, failed(nil, "42883"), .failed(code: "42883")),
        (.sqlite, failed(5, "SQLITE_BUSY", isStop: true), .locked),
        (.libsql, failed(isStop: true), .notReadYet),
        (.sqlserver, failed(229, isRefusal: true), .missingRight(nil)),
        (.mysql, .queryFailed(message: "sekret_name", code: nil), .failed(code: nil)),
    ] as [(DriverID, DriverError, RoutineGap)])
    func anErrorIsAReasonWithoutItsWords(driver: DriverID, error: DriverError, gap: RoutineGap) {
        #expect(RoutineGap.reason(for: error, driver: driver) == gap)
    }

    /// The limit that the app gave a statement. These drivers report the end of
    /// it as they report a stop.
    @Test(arguments: [DriverID.postgres, .mysql])
    func aLimitOfTheAppIsNotReadYet(driver: DriverID) {
        #expect(RoutineGap.reason(for: DriverError.cancelled, driver: driver) == .notReadYet)
    }

    /// They have no such limit.
    @Test(arguments: [DriverID.sqlserver, .sqlite, .libsql])
    func aStopHasNoReason(driver: DriverID) {
        #expect(RoutineGap.reason(for: DriverError.cancelled, driver: driver) == nil)
    }

    @Test func whatIsNoAnswerOfTheServerHasNoReason() async {
        for error in [DriverError.connectionLost("gone"), .notConnected, .unsupported("none")] {
            #expect(RoutineGap.reason(for: error, driver: .postgres) == nil)
        }
        #expect(RoutineGap.reason(for: CancellationError(), driver: .postgres) == nil)
    }

    /// A server can call the end of a statement that was cancelled an error.
    @Test(arguments: [(failed(1222), .sqlserver), (.cancelled, .postgres), (.cancelled, .mysql)] as [(DriverError, DriverID)])
    func aCancelledTaskHasNoReason(error: DriverError, driver: DriverID) async {
        let stopped = Task { () -> RoutineGap? in
            while !Task.isCancelled { await Task.yield() }
            return RoutineGap.reason(for: error, driver: driver)
        }
        stopped.cancel()
        #expect(await stopped.value == nil)
    }
}
