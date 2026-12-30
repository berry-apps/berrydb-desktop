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
            // To describe a view, every server that refuses it wants this one.
            Evidence(count: .notCounted, readAt: readAt, reason: Evidence.Reason(gap, needing: "SELECT"))
        }
    }
}

extension Evidence.Reason {
    /// - Parameter right: the one that a refusal without a name stands for.
    package init(_ gap: RoutineGap, needing right: String) {
        self = switch gap {
        case .missingRight(let named): .missingRight(named ?? right)
        case .failed(let code): .serverError(code: code)
        case .locked, .notReadYet: .stoppedByServer
        case .unknown: .unknown
        default: .notGiven
        }
    }
}
