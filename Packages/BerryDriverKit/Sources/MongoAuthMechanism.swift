/// A mechanism a MongoDB connection can sign in with, named as in the
/// `authMechanism` option of a connection string:
/// https://github.com/mongodb/specifications/blob/master/source/auth/auth.md.
/// A connection that names none negotiates one with the server.
public enum MongoAuthMechanism: String, Sendable, CaseIterable {
    case scramSHA256 = "SCRAM-SHA-256"
    case scramSHA1 = "SCRAM-SHA-1"

    /// Mechanisms the specification defines and the driver does not have.
    private static let unsupportedNames = ["PLAIN", "MONGODB-X509", "GSSAPI", "MONGODB-AWS", "MONGODB-OIDC"]

    public enum NameError: Error, Equatable {
        /// A mechanism of the specification, by its name there.
        case unsupported(String)
        /// Text that names no known mechanism. It is not carried along: in
        /// a mistyped connection string it can be part of a password.
        case unknown
    }

    /// The mechanism called `name`, in any letter case. An unusable name is
    /// an error and never the negotiated mechanism, which may be a weaker
    /// one than the name asked for.
    public init(named name: String) throws {
        let name = name.uppercased()
        if let mechanism = Self(rawValue: name) {
            self = mechanism
        } else if Self.unsupportedNames.contains(name) {
            throw NameError.unsupported(name)
        } else {
            throw NameError.unknown
        }
    }
}
