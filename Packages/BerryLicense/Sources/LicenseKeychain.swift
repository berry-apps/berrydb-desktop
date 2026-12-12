import BerryCredentials
import Foundation

/// Keychain storage for the AI bearer token (secrets
/// live in the Keychain). Separate from the DB-secret path because it is a
/// different kind of secret with its own lifecycle.
enum LicenseKeychain {
    private static let item = KeychainItem(service: "dev.berrydb.license", account: "api_token")

    static func saveToken(_ token: String) {
        try? MigratingKeychain.standard.write(Data(token.utf8), to: item)
    }

    static func readToken() -> String? {
        guard let data = try? MigratingKeychain.standard.read(item) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteToken() {
        try? MigratingKeychain.standard.delete(item)
    }
}
