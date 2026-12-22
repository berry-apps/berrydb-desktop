import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// What a connection signs in with, apart from the password.
struct MongoCredentials: Sendable {
    let username: String
    /// The database the user is defined in.
    let authDatabase: String
    /// The mechanism the connection names; nil negotiates it.
    let mechanism: MongoAuthMechanism?
}

/// The first command on every socket:
/// https://github.com/mongodb/specifications/blob/master/source/mongodb-handshake/handshake.md.
enum MongoHandshake {
    /// The specification requires `isMaster` with `helloOk` here, not
    /// `hello`, from a driver that does not request the Stable API, for
    /// servers that do not support `hello`.
    ///
    /// `backpressure: "2"`, which the specification asks of a driver that
    /// retries commands an overloaded server sheds, is left out: this
    /// driver has no such retries, and the field would claim it does.
    static func initialCommand(credentials: MongoCredentials?, appName: String?) -> BerryDocument {
        var fields: [(String, BerryDocument)] = [
            ("isMaster", .int(1)),
            ("helloOk", .bool(true)),
            ("client", clientMetadata(appName: appName)),
        ]
        if let credentials, credentials.mechanism == nil {
            fields.append(("saslSupportedMechs", .string("\(credentials.authDatabase).\(credentials.username)")))
        }
        return .object(fields)
    }

    /// The mechanism to sign in with, given the reply to `initialCommand`.
    /// SCRAM-SHA-1 without a list, or with one that lacks SCRAM-SHA-256, is
    /// the specification's default:
    /// https://github.com/mongodb/specifications/blob/master/source/auth/auth.md#default-authentication-methods.
    static func mechanism(for credentials: MongoCredentials, reply: MongoHelloResponse) -> MongoAuthMechanism {
        if let named = credentials.mechanism { return named }
        let listed = reply.saslSupportedMechs ?? []
        return listed.contains(MongoAuthMechanism.scramSHA256.rawValue) ? .scramSHA256 : .scramSHA1
    }

    /// The server refuses the handshake above either limit
    /// (https://github.com/mongodb/specifications/blob/master/source/mongodb-handshake/handshake.md#limitations).
    static let maximumMetadataBytes = 512
    static let maximumAppNameBytes = 128

    /// Names the client in the server's log and in `currentOp`. The driver
    /// must not make up an application name, so without one the field is
    /// left out.
    static func clientMetadata(
        appName: String?,
        driverVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> BerryDocument {
        func metadata(version: String, osDetails: [(String, BerryDocument)]) -> BerryDocument {
            var fields: [(String, BerryDocument)] = []
            if let appName, !appName.isEmpty {
                let name = prefix(of: appName, maximumBytes: maximumAppNameBytes)
                fields.append(("application", .object([("name", .string(name))])))
            }
            fields.append(("driver", .object([("name", .string("BerryDB")), ("version", .string(version))])))
            fields.append(("os", .object([("type", .string("Darwin"))] + osDetails)))
            return .object(fields)
        }

        let full = metadata(version: driverVersion, osDetails: [
            ("name", .string("macOS")),
            ("architecture", .string(architecture)),
            ("version", .string("\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)")),
        ])
        if BSON.encode(full).count <= maximumMetadataBytes { return full }
        // The order the specification sets: the details of `os` go first.
        // `env` and `platform`, the other fields it names, are never sent.
        let short = metadata(version: driverVersion, osDetails: [])
        let excess = BSON.encode(short).count - maximumMetadataBytes
        guard excess > 0 else { return short }
        let version = prefix(of: driverVersion, maximumBytes: driverVersion.utf8.count - excess)
        return metadata(version: version, osDetails: [])
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    /// The longest start of `string` that fits, without splitting a
    /// character's bytes.
    private static func prefix(of string: String, maximumBytes: Int) -> String {
        var result = String.UnicodeScalarView()
        var bytes = 0
        for scalar in string.unicodeScalars {
            bytes += UTF8.width(scalar)
            guard bytes <= maximumBytes else { break }
            result.append(scalar)
        }
        return String(result)
    }
}
