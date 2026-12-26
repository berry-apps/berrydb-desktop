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
        let what = "\"\(value)\" in \(column) is in an hour that comes twice in the time zone of the session, when the clocks go back."
        guard let line else { return what }
        return "Line \(line): \(what) Run SET time_zone = '+00:00' before the import."
    }
}

/// The time zone of the session is not the one that the rows of a grid were
/// read in, or that one is not known. A key without a zone could then find
/// another row. Nothing was saved.
public struct TimeZoneChangedError: LocalizedError, Equatable {
    /// The one the rows were read in, nil when it is not known. With it back
    /// the save goes through, where reading the rows again drops the changes.
    public let zone: String?

    /// `zone` as the server named it. It is shown within a statement to run,
    /// so one that could end its quotes is left out.
    public init(zone: String? = nil) {
        guard let zone, !zone.isEmpty, !zone.contains("'"), !zone.contains("\\") else {
            self.zone = nil
            return
        }
        self.zone = zone
    }

    public var errorDescription: String? {
        guard let zone else {
            return "The time zone of the session is not known to be the one that the rows were read in. Read them again before changing them."
        }
        return "The time zone of the session is no longer \(zone), in which the rows were read. Set it again before changing them."
    }
}

/// MySQL reads what is written to a `TIMESTAMP` and compared with one as the
/// clock of the session shows it
/// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html). When the clocks go
/// back, two moments show the same, so a key can find the other of two rows
/// and a value be stored as the other moment. No form of a literal that all
/// versions take tells them apart. A change with such a time is refused.
enum RepeatedHours {
    struct Place {
        let literal: String
        let error: RepeatedHourError
        /// The time has `Z` or an offset, so its literal is one moment in
        /// whatever zone.
        let isMoment: Bool
    }

    /// Each is a subquery of its own.
    private static let timesPerStatement = 50

    /// Throws the error of a place whose time comes twice. The server is
    /// asked, since only it has the rules of its time zones.
    ///
    /// Not needed in a zone that has one offset (`Zone.repeatsHours`).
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
            let answers = try await firstRow(of: sql, on: session, authorization: authorization)
            for (index, literal) in chunk.enumerated() where !answers.indices.contains(index) || answers[index] != .int(0) {
                if let error = errors[literal] { throw error }
            }
        }
    }

    struct Zone {
        /// As in `QueryStats.timestampZones`.
        let name: String
        let repeatsHours: Bool
    }

    /// The time zone that `session` has now, nil where the server does not
    /// tell it. Every literal of a moment names it as well, so there a save
    /// with one fails by itself.
    static func zone(
        of session: Session, dialect: any MomentLiteralWriting, authorization: WriteAuthorization
    ) async throws -> Zone? {
        let sql = "SELECT \(dialect.sessionTimeZone) AS zone, \(dialect.systemTimeZone) AS system_zone"
        let answer: [BerryValue]
        do {
            answer = try await firstRow(of: sql, on: session, authorization: authorization)
        } catch let error as DriverError {
            // Not a lost connection or a stop. MySQL goes on with a
            // transaction after a statement it refused.
            guard case .queryFailed = error, !error.isStopByServer else { throw error }
            return nil
        }
        guard answer.count == 2, let name = answer[0].displayString else { return nil }
        return Zone(name: name, repeatsHours: !dialect.hasOneOffset(zone: name, system: answer[1].displayString))
    }

    private static func firstRow(of sql: String, on session: Session, authorization: WriteAuthorization) async throws -> [BerryValue] {
        var row: [BerryValue] = []
        let events = QueryService.execute(
            sql, on: session, autoLimit: nil, recordHistory: false,
            authorization: authorization.covering(rowCheck: sql, driver: session.config.driver)
        )
        for try await event in events {
            if case .rows(let rows) = event { row += rows.first ?? [] }
        }
        // A stream that is cancelled ends without an error.
        try Task.checkCancellation()
        return row
    }
}

extension ChangeSet {
    /// Throws `RepeatedHourError` when a key or a new value is a time that
    /// comes twice, and `TimeZoneChangedError` when one has no zone and was
    /// read in another than the session has now.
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
        let zone = try await RepeatedHours.zone(of: session, dialect: dialect, authorization: authorization)
        if !timestampZones.isEmpty, places.contains(where: { !$0.isMoment }) {
            guard let zone, timestampZones == [zone.name] else {
                throw TimeZoneChangedError(zone: timestampZones.count == 1 ? timestampZones.first : nil)
            }
        }
        guard let zone, zone.repeatsHours else { return }
        try await RepeatedHours.requireNone(in: places, dialect: dialect, on: session, authorization: authorization)
    }

    private func add(
        _ values: [(column: String, value: BerryValue)], to places: inout [RepeatedHours.Place], dialect: any MomentLiteralWriting
    ) {
        for (column, value) in values where !value.isNull {
            // A zero date is no moment: a session of any zone reads it the same.
            if case .text(let text) = value, text.hasPrefix("0000-00-00") { continue }
            guard let type = catalogType(of: column), dialect.isMomentType(type) else { continue }
            let isMoment = switch value {
            case .timestamp(_, let hasTimezone): hasTimezone
            case .text(let text): dialect.momentLiteral(text) != nil
            default: false
            }
            let error = RepeatedHourError(column: column, value: value.displayString ?? "")
            places.append(.init(literal: dialect.literal(value, catalogType: type), error: error, isMoment: isMoment))
        }
    }
}
