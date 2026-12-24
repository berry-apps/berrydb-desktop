import BerryDriverKit

/// Every row that `sql` answers with on `connection`.
@discardableResult
public func rows(_ sql: String, on connection: any DriverConnection) async throws -> [[BerryValue]] {
    var rows: [[BerryValue]] = []
    for try await event in connection.execute(sql) {
        if case .rows(let batch) = event { rows += batch }
    }
    return rows
}
