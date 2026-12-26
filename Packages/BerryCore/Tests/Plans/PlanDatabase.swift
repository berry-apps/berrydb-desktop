import BerryDriverKit
import BerryDriverTestKit
import Foundation

@testable import BerryCore

/// `body` on a connection to a database of its own, in which every statement
/// of `setup` was run. `dropping` is the start of the statement that removes
/// the database if there is one, and `options` its end.
func withPlanDatabase(
    of setup: [String], dropping: String, options: String = "", on main: String?,
    connect: (String?) async throws -> any DriverConnection, body: (any DriverConnection) async throws -> Void
) async throws {
    let admin = try await connect(main), database = "berry_plans"
    let drop = "\(dropping) \(database)\(options)"
    var failure: (any Error)?
    do {
        try await rows(drop, on: admin)
        try await rows("CREATE DATABASE \(database)", on: admin)
        let connection = try await connect(database)
        do {
            for sql in setup { try await rows(sql, on: connection) }
            try await body(connection)
        } catch {
            failure = error
        }
        await connection.close()
    } catch {
        failure = error
    }
    _ = try? await rows(drop, on: admin)
    await admin.close()
    if let failure { throw failure }
}
