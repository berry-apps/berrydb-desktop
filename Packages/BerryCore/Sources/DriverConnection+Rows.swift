import BerryDriverKit

extension DriverConnection {
    /// Every row that `sql` answers with, for an answer that is known to be
    /// short.
    nonisolated func allRows(_ sql: String) async throws -> [[BerryValue]] {
        var rows: [[BerryValue]] = []
        for try await event in execute(sql) {
            if case .rows(let batch) = event { rows += batch }
        }
        return rows
    }
}
