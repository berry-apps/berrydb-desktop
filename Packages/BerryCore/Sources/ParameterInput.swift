import BerryDriverKit
import Foundation

/// What the user filled in for a parameter, before it is a value.
public struct ParameterInput: Sendable, Equatable {
    public enum Problem: Error, Sendable, Equatable {
        /// Nothing was filled in. An empty text is a value.
        case missing
        case doesNotFit(ParameterType)
        /// MySQL's DATETIME has no offset from UTC
        /// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html): MySQL
        /// converts one to the time zone of the session, and MariaDB does
        /// not take it.
        case offset
    }

    public var type = ParameterType.text
    /// Nil until something was filled in.
    public var text: String?
    public var isNull = false

    public init(type: ParameterType = .text, text: String? = nil, isNull: Bool = false) {
        self.type = type
        self.text = text
        self.isNull = isNull
    }

    public func value(for driver: DriverID) throws(Problem) -> SQLParameter {
        if isNull { return .null }
        guard let text else { throw .missing }
        if type == .text { return .text(text) }
        let written = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !written.isEmpty else { throw .missing }
        switch type {
        case .text:
            return .text(text)
        case .integer:
            guard let number = Int64(written) else { throw .doesNotFit(type) }
            return .int(number)
        case .decimal:
            // SQL Server has 38 digits, the fewest of the engines. Not `\d`,
            // here and below, which also takes the digits of other scripts.
            guard written.wholeMatch(of: /[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)/) != nil,
                  written.filter(\.isNumber).count <= 38 else {
                throw .doesNotFit(type)
            }
            return .text(written)
        case .boolean:
            guard let value = Bool(written.lowercased()) else { throw .doesNotFit(type) }
            return .bool(value)
        case .date:
            guard Self.isDate(written) else { throw .doesNotFit(type) }
            return .text(written)
        case .timestamp:
            let time = /([^T ]+)[T ]([01][0-9]|2[0-3]):[0-5][0-9](?::[0-5][0-9](?:\.[0-9]{1,7})?)?(Z|[+-][0-9]{2}:[0-9]{2})?/
            guard let match = written.wholeMatch(of: time), Self.isDate(String(match.1)) else { throw .doesNotFit(type) }
            if match.3 != nil, driver == .mysql { throw .offset }
            return .text(written)
        }
    }

    private static func isDate(_ text: String) -> Bool {
        guard let match = text.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})/) else { return false }
        let day = DateComponents(
            calendar: Calendar(identifier: .gregorian), year: Int(match.1), month: Int(match.2), day: Int(match.3)
        )
        return day.year != 0 && day.isValidDate
    }
}
