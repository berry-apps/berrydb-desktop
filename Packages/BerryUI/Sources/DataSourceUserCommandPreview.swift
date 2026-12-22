/// Renders user administration on a document store as the mongosh command
/// it maps to. The text is shown before the command runs and in the write
/// confirmation, and is not what goes on the wire: `MongoConnection` builds
/// typed admin commands itself.
enum DataSourceUserCommandPreview {
    /// What stands in for the password. A preview stays on screen while the
    /// sheet is open and a confirmation lists it again, so neither ever
    /// receives the password itself.
    static let maskedPassword = "********"

    static func render(username: String, roles: [String]) -> String {
        let rolesText = roles.map { "\"\($0)\"" }.joined(separator: ", ")
        return "db.createUser({user: \"\(username)\", pwd: \"\(maskedPassword)\", roles: [\(rolesText)]})"
    }

    static func renderDrop(username: String) -> String {
        "db.dropUser(\"\(username)\")"
    }
}
