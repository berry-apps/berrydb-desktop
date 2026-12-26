import BerryDataSourceKit
import BerryDriverKit

extension MongoConnection: DatabaseListing {
    public nonisolated var workingDatabase: String { database }

    /// Without `authorizedDatabases` the server gives all databases to an
    /// account that may list them, and to any other one those it has rights in
    /// (https://www.mongodb.com/docs/manual/reference/command/listDatabases/).
    public func databases() async throws -> [DatabaseInfo] {
        guard !isClosed else { throw DataSourceError.notConnected }
        let answer = try await client.runCommand(
            .object([("listDatabases", .int(1)), ("nameOnly", .bool(true))]), database: "admin"
        )
        guard case .array(let entries)? = answer["databases"] else { return [] }
        let names = entries.compactMap { entry -> String? in
            guard case .string(let name)? = entry["name"] else { return nil }
            return name
        }
        return names.sorted().map { DatabaseInfo(name: $0, isSystem: ["admin", "config", "local"].contains($0)) }
    }
}
