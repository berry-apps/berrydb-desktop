import BerryDataSourceKit

/// Renders user administration on a document store as the mongosh command
/// it maps to. The text is shown before the command runs and in the write
/// confirmation, and is not what goes on the wire: `MongoConnection` builds
/// typed admin commands itself.
enum DataSourceUserCommandPreview {
    /// What stands in for the password. A preview stays on screen while the
    /// sheet is open and a confirmation lists it again, so neither ever
    /// receives the password itself.
    static let maskedPassword = "********"

    static func render(username: String, roles: [String], scope: DataSourceAccountScope? = nil) -> String {
        let texts = roles.map { role -> String in
            guard let scope else { return "\"\(role)\"" }
            return "{role: \"\(role)\", db: \"\(scope.roles)\"}"
        }
        let rolesText = texts.joined(separator: ", ")
        return "\(database(scope)).createUser({user: \"\(username)\", pwd: \"\(maskedPassword)\", roles: [\(rolesText)]})"
    }

    static func renderDrop(username: String, scope: DataSourceAccountScope? = nil) -> String {
        "\(database(scope)).dropUser(\"\(username)\")"
    }

    static func renderPasswordChange(username: String, scope: DataSourceAccountScope? = nil) -> String {
        "\(database(scope)).updateUser(\"\(username)\", {pwd: \"\(maskedPassword)\"})"
    }

    private static func database(_ scope: DataSourceAccountScope?) -> String {
        scope.map { "db.getSiblingDB(\"\($0.accounts)\")" } ?? "db"
    }
}
