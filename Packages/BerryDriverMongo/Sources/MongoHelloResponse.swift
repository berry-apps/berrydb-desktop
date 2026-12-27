import BerryDataSourceKit
import Foundation

/// The subset of a `hello` or `isMaster` reply this driver reads, for
/// finding the primary and choosing the sign-in mechanism. Field names/values
/// verified against a real `mongod` (both standalone and a replica-set
/// member) rather than assumed from memory, same discipline as `BSON`/`SCRAM`.
struct MongoHelloResponse: Sendable, Equatable {
    /// `true` on a writable primary AND on a standalone `mongod` (which has
    /// no concept of "not primary" — it answers `true` for its own writes).
    /// `false` only on a secondary/arbiter member of a replica set. `nil`
    /// when the field is absent entirely — treated the same as `true`
    /// (assume the connected node is usable) so this stays additive for
    /// every pre-existing call site/stub that only ever sent `{ok: 1}`.
    /// `isMaster` reports the same under `ismaster`, read when this field is
    /// missing, in the order the specification sets:
    /// https://github.com/mongodb/specifications/blob/master/source/server-discovery-and-monitoring/server-discovery-and-monitoring.md.
    let isWritablePrimary: Bool?
    /// "host:port" of the actual primary — only meaningful when
    /// `isWritablePrimary == false`.
    let primary: String?
    /// The replica set this node belongs to; absent on a standalone.
    let setName: String?
    /// Whether the server takes `hello` for later topology checks. The
    /// driver makes none yet.
    let helloOk: Bool
    /// The mechanisms the user of the handshake can sign in with. Names the
    /// driver does not know are kept: the specification forbids rejecting
    /// them.
    let saslSupportedMechs: [String]?
    /// The newest wire protocol the server speaks.
    let maxWireVersion: Int?
    /// Whether the server is the router of a sharded cluster, and the number
    /// it gave this connection
    /// (https://www.mongodb.com/docs/manual/reference/command/hello/).
    let isRouter: Bool
    let connectionID: Int64?
    /// The longest message the server takes, in bytes.
    let maxMessageSizeBytes: Int64?

    init(_ reply: BerryDocument) {
        if case .bool(let v)? = reply["isWritablePrimary"] {
            isWritablePrimary = v
        } else if case .bool(let v)? = reply["ismaster"] {
            isWritablePrimary = v
        } else {
            isWritablePrimary = nil
        }
        if case .string(let v)? = reply["primary"] {
            primary = v
        } else {
            primary = nil
        }
        if case .string(let v)? = reply["setName"] {
            setName = v
        } else {
            setName = nil
        }
        helloOk = reply["helloOk"] == .bool(true)
        isRouter = reply["msg"] == .string("isdbgrid")
        connectionID = reply["connectionId"]?.integer
        maxMessageSizeBytes = reply["maxMessageSizeBytes"]?.integer
        if case .array(let names)? = reply["saslSupportedMechs"] {
            saslSupportedMechs = names.compactMap { name -> String? in
                guard case .string(let name) = name else { return nil }
                return name
            }
        } else {
            saslSupportedMechs = nil
        }
        if let version = reply["maxWireVersion"]?.integer {
            maxWireVersion = Int(exactly: version)
        } else {
            maxWireVersion = nil
        }
    }
}
