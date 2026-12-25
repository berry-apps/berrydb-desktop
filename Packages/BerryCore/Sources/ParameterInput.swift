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
            // SQL Server has 38 digits, the fewest of the engines.
            guard written.wholeMatch(of: /[+-]?(\d+(\.\d*)?|\.\d+)/) != nil, written.filter(\.isNumber).count <= 38 else {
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
            guard let match = written.wholeMatch(
                of: /(\d{4}-\d{2}-\d{2})[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,7})?)?(Z|[+-]\d{2}:\d{2})?/
            ), Self.isDate(String(match.1)), Int(match.2)! < 24, Int(match.3)! < 60, match.4.map({ Int($0)! < 60 }) ?? true
            else { throw .doesNotFit(type) }
            if match.5 != nil, driver == .mysql { throw .offset }
            return .text(written)
        }
    }

    private static func isDate(_ text: String) -> Bool {
        guard let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2})/) else { return false }
        let day = DateComponents(
            calendar: Calendar(identifier: .gregorian), year: Int(match.1), month: Int(match.2), day: Int(match.3)
        )
        return day.year != 0 && day.isValidDate
    }
}
