import Foundation

extension RoutineUse {
    /// How the use itself is known, which `basis` alone decides. What could
    /// not be read of the routine is in `RoutineUses.gaps`.
    /// - Parameter readAt: when the server gave the use, or the text that it
    ///   was found in.
    public func evidence(readAt: Date?) -> Evidence {
        switch basis {
        case .server: Evidence(count: .exact, source: .catalog, readAt: readAt)
        case .text: Evidence(count: .estimate, source: .definitionText, readAt: readAt)
        }
    }
}

extension ViewColumns {
    /// How it is known where `column` comes from, or that it comes from no
    /// single column.
    public func evidence(of column: String, readAt: Date?) -> Evidence {
        switch origin(of: column) {
        case .column, .noSingleColumn:
            isFoundInText
                ? Evidence(count: .estimate, source: .definitionText, readAt: readAt) : Evidence(count: .exact, source: .catalog, readAt: readAt)
        case .notKnown(let gap):
            Evidence(count: .notCounted, readAt: readAt, reason: Self.reason(gap))
        }
    }

    private static func reason(_ gap: RoutineGap) -> Evidence.Reason {
        switch gap {
        // To describe a view, every server that refuses it wants this one.
        case .missingRight(let right): .missingRight(right ?? "SELECT")
        case .failed(let code): .serverError(code: code)
        case .locked, .notReadYet: .stoppedByServer
        case .unknown: .unknown
        default: .notGiven
        }
    }
}
