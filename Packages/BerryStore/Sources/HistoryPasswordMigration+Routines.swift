import BerryCore
import BerryDriverKit

extension HistoryPasswordMigration.Rule {
    /// The work of the migration `v254-mask-routine-texts`: a statement that
    /// creates a function, a procedure or a trigger, or runs a block, is read
    /// by the rule of `SQLSecretRedactor`. Every other statement stays.
    ///
    /// The rule is that of the build that runs the migration, unlike
    /// `accounts`, so two stores can differ by that build. When the rule
    /// learns more, rows that were read here need a new migration with it.
    static let routines = Self(
        words: SQLSecretRedactor.wordsOfRoutines, heads: SQLSecretRedactor.headsOfRoutines, readsBehindNUL: true,
        read: { sql, driver in readAgain(sql, driver) { SQLSecretRedactor.holdsRoutine(sql, driver: $0) } }
    )

    /// The work of the migration `v255-read-history-again`: every other
    /// statement is read by the rule of `SQLSecretRedactor` too. A text with a
    /// routine belongs to `routines` as a whole. In the result of a script each
    /// statement stands alone, so there both kinds are read.
    ///
    /// As there, the rule is that of the build that runs the migration.
    static let statements = Self(
        words: SQLSecretRedactor.wordsOfPasswords, readsBehindNUL: true, losesPlan: true,
        read: { sql, driver in readAgain(sql, driver) { !SQLSecretRedactor.holdsRoutine(sql, driver: $0) } },
        readInResult: { readAgain($0, $1) { _ in true } }
    )

    /// - Parameter isRead: Whether the statement belongs to the rule.
    private static func readAgain(
        _ sql: String, _ driver: String?, if isRead: (DriverID?) -> Bool
    ) -> HistoryPasswordMigration.Masked {
        let driver = driver.flatMap(DriverID.init(rawValue:))
        // What is masked can change how the text around it reads, so it is
        // read until it stays the same. A second run then changes nothing.
        var readings = [sql]
        if isSQL(sql, driver), isRead(driver) {
            for _ in 0..<mostReadings {
                let next = SQLSecretRedactor.redact(readings[readings.count - 1], driver: driver)
                guard next != readings.last else { break }
                readings.append(next)
            }
        }
        let earlier = Array(readings.dropLast())
        return HistoryPasswordMigration.Masked(sql: readings[earlier.count], hasPassword: !earlier.isEmpty) {
            SQLSecretRedactor.redact(message: $0, of: earlier, driver: driver)
        }
    }

    /// Two are enough for a text that a person would write.
    private static let mostReadings = 16

    /// A script of a store without SQL is no SQL, so these rules do not fit it.
    /// Neither is the JSON of a request to the item API of DynamoDB.
    private static func isSQL(_ text: String, _ driver: DriverID?) -> Bool {
        if let driver, !StatementParameters.isSQL(driver) { return false }
        guard driver == nil || driver == .dynamodb else { return true }
        return text.first { !$0.isWhitespace } != "{"
    }
}
