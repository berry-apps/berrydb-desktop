import BerryDriverKit
import Foundation

/// A time for a `TIMESTAMP` of MySQL that the server would read as one of two
/// moments. Nothing was saved.
public struct RepeatedHourError: LocalizedError, Equatable {
    public let column: String
    /// As it is shown, or as it stands in the file.
    public let value: String
    /// The line of the file that is imported.
    public let line: Int?

    public init(column: String, value: String, line: Int? = nil) {
        self.column = column
        self.value = value
        self.line = line
    }

    public var errorDescription: String? {
        (line.map { "Line \($0): " } ?? "")
            + "\"\(value)\" in \(column) is in an hour that comes twice in the time zone of the session, when the clocks go back."
    }
}

/// MySQL reads what is written to a `TIMESTAMP` and compared with one as the
/// clock of the session shows it
/// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html). When the clocks go
/// back, two moments show the same, so a key can find the other of two rows
/// and a value be stored as the other moment. No form of a literal that all
/// versions take tells them apart. A change with such a time is refused.
enum RepeatedHours {
    typealias Place = (literal: String, error: RepeatedHourError)

    /// Each is a subquery of its own.
    private static let timesPerStatement = 50

    /// Throws the error of a place whose time comes twice. The server is
    /// asked, since only it has the rules of its time zones.
    static func requireNone(
        in places: [Place], dialect: any MomentLiteralWriting, on session: Session, authorization: WriteAuthorization
    ) async throws {
        var errors: [String: RepeatedHourError] = [:]
        for place in places where errors[place.literal] == nil { errors[place.literal] = place.error }
        let literals = errors.keys.sorted()
        for start in stride(from: 0, to: literals.count, by: timesPerStatement) {
            let chunk = Array(literals[start..<min(start + timesPerStatement, literals.count)])
            let questions = chunk.enumerated().map { "\(dialect.countOfSameTime(as: $0.element)) AS time\($0.offset)" }
            let sql = "SELECT " + questions.joined(separator: ", ")
            var answers: [BerryValue] = []
            let events = QueryService.execute(
                sql, on: session, autoLimit: nil, recordHistory: false,
                authorization: authorization.covering(rowCheck: sql, driver: session.config.driver)
            )
            for try await event in events {
                if case .rows(let rows) = event { answers += rows.first ?? [] }
            }
            // A stream that is cancelled ends without an error.
            try Task.checkCancellation()
            for (index, literal) in chunk.enumerated() where !answers.indices.contains(index) || answers[index] != .int(0) {
                if let error = errors[literal] { throw error }
            }
        }
    }
}

extension ChangeSet {
    /// Throws `RepeatedHourError` when a key or a new value is a time that
    /// comes twice.
    func requireSingleMoments(on session: Session, authorization: WriteAuthorization) async throws {
        guard let dialect = session.dialect as? any MomentLiteralWriting else { return }
        var places: [RepeatedHours.Place] = []
        for change in changes {
            var values = change.key ?? [:]
            switch change {
            case .update(_, let cells): add(cells.map { ($0.column, $0.value) }, to: &places, dialect: dialect)
            case .insert(let added): values = added
            case .delete: break
            }
            add(values.map { ($0.key, $0.value) }, to: &places, dialect: dialect)
        }
        guard !places.isEmpty else { return }
        try await RepeatedHours.requireNone(in: places, dialect: dialect, on: session, authorization: authorization)
    }

    private func add(
        _ values: [(column: String, value: BerryValue)], to places: inout [RepeatedHours.Place], dialect: any MomentLiteralWriting
    ) {
        for (column, value) in values where !value.isNull {
            guard let type = catalogType(of: column), dialect.isMomentType(type) else { continue }
            let error = RepeatedHourError(column: column, value: value.displayString ?? "")
            places.append((literal: dialect.literal(value, catalogType: type), error: error))
        }
    }
}
