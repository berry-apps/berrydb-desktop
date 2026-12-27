import BerryDataSourceKit
import BerryDriverKit
import Foundation

/// What the server runs, from `$currentOp`
/// (https://www.mongodb.com/docs/manual/reference/operator/aggregation/currentOp/),
/// and `killOp`
/// (https://www.mongodb.com/docs/manual/reference/command/killOp/).
extension MongoConnection: OperationMonitoring {
    /// Marks the app's own request, which is running while it is answered.
    private static let comment = "BerryDB list of operations"
    private static let maxTimeMS: Int64 = 15_000

    /// `Unauthorized` and `MaxTimeMSExpired`
    /// (https://github.com/mongodb/mongo/blob/v8.0/src/mongo/base/error_codes.yml).
    private static let unauthorized: Int32 = 13
    private static let tookTooLong: Int32 = 50

    public func operations(
        ownConnections: [ServerSessionID: OwnSessionRole], knownAccess: ActivityAccess?
    ) async throws -> ActivitySnapshot {
        let isRouter = await client.server?.isRouter == true
        let isLimited = knownAccess?.leavesOutSessions == true
        var access = isLimited ? knownAccess ?? ActivityAccess() : ActivityAccess()
        let documents: [BerryDocument]
        do {
            documents = try await currentOperations(ofAllUsers: !isLimited, isRouter: isRouter)
        } catch DriverError.queryFailed(let message, let code, _) where !isLimited && code != Self.tookTooLong {
            // Those of everybody take the privilege `inprog`; one's own do
            // not on a server that is no router.
            documents = try await currentOperations(ofAllUsers: false, isRouter: isRouter)
            access.leavesOutSessions = true
            if code == Self.unauthorized { access.missingViewPrivilege = "inprog" } else { access.listFailure = message }
        }
        let sessions = documents.compactMap { Self.snapshot($0, isRouter: isRouter, ownConnections: ownConnections) }
        return ActivitySnapshot(sessions: sessions, access: access)
    }

    public func stopOperation(_ id: ServerSessionID) async throws {
        _ = try await run(.object([("killOp", .int(1)), ("op", Self.operand(id))]), named: "killOp")
    }

    public nonisolated func stopCommand(for id: ServerSessionID) -> String {
        "db.adminCommand({ killOp: 1, op: \(ExtendedJSON.text(Self.operand(id))) })"
    }

    /// A router names an operation of a shard "shard:number".
    private static func operand(_ id: ServerSessionID) -> BerryDocument {
        Int64(id.text).map { .int($0) } ?? .string(id.text)
    }

    /// A router is asked for its own operations: each is there once, however
    /// many shards work on it, and stopping it there stops the reads of all
    /// of them.
    private func currentOperations(ofAllUsers: Bool, isRouter: Bool) async throws -> [BerryDocument] {
        var options: [(String, BerryDocument)] = [("allUsers", .bool(ofAllUsers))]
        if isRouter { options.append(("localOps", .bool(true))) }
        let pipeline: [BerryDocument] = [
            .object([("$currentOp", .object(options))]), .object([("$match", .object([("active", .bool(true))]))]),
        ]
        var reply = try await run(.object([
            ("aggregate", .int(1)), ("pipeline", .array(pipeline)), ("cursor", .object([])),
            ("maxTimeMS", .int(Self.maxTimeMS)), ("comment", .string(Self.comment)),
        ]), named: "$currentOp")
        var documents = Self.batch("firstBatch", of: reply)
        while let cursor = reply["cursor"]?["id"]?.integer, cursor != 0 {
            reply = try await run(
                .object([("getMore", .int(cursor)), ("collection", .string("$cmd.aggregate"))]), named: "$currentOp"
            )
            documents += Self.batch("nextBatch", of: reply)
        }
        return documents
    }

    private static func batch(_ name: String, of reply: BerryDocument) -> [BerryDocument] {
        guard case .array(let documents)? = reply["cursor"]?[name] else { return [] }
        return documents
    }

    /// Hosted servers refuse some commands, and what they say often leaves
    /// out which.
    private func run(_ command: BerryDocument, named name: String) async throws -> BerryDocument {
        guard !isClosed else { throw DriverError.notConnected }
        let reply: BerryDocument
        do {
            reply = try await client.reply(to: command, database: "admin")
        } catch DataSourceError.cancelled {
            throw DriverError.cancelled
        } catch DataSourceError.connectionLost(let detail) {
            throw DriverError.connectionLost(detail)
        } catch {
            throw DriverError.connectionLost(error.localizedDescription)
        }
        guard let refusal = MongoWireClient.refusal(in: reply) else { return reply }
        let code = reply["code"]?.integer.flatMap(Int32.init(exactly:))
        throw DriverError.queryFailed(message: "\(name): \(refusal)", code: code)
    }

    // MARK: Reading

    /// Nil for what is no operation, and for the request that asked.
    static func snapshot(
        _ document: BerryDocument, isRouter: Bool, ownConnections: [ServerSessionID: OwnSessionRole] = [:]
    ) -> SessionSnapshot? {
        let id: String? = document["opid"]?.words ?? document["opid"]?.integer.map { String($0) }
        let type: String = document["type"]?.words ?? "op"
        let command = document["command"] ?? .null
        guard let id, type == "op", command["comment"] != .string(comment) else { return nil }
        let kind = document["op"]?.words ?? ""
        let namespace = document["ns"]?.words ?? ""
        let database = namespace.prefix { $0 != "." }
        let collection = namespace.dropFirst(database.count + 1)
        let connection = document["connectionId"]?.integer.map { ServerSessionID($0) }
        var user = ""
        if case .array(let users)? = document["effectiveUsers"] { user = users.first?["user"]?.words ?? "" }
        // A cursor's later batches are read by a command without the query.
        let shown = document["cursor"]?["originatingCommand"] ?? command
        let step: String = document["msg"]?.words ?? ""
        let isIndexBuild = command["createIndexes"] != nil || step.hasPrefix("Index Build")
        let isWaiting = document["waitingForLock"] == .bool(true)
        // The members of a replica set copy its log from each other
        // (https://www.mongodb.com/docs/manual/core/replica-set-oplog/).
        let isCopying = kind == "getmore" && namespace == "local.oplog.rs"
        let isServers = connection == nil || user == "__system" || kind == "none"
        let isInternal = isServers || isCopying || isWatching(command)
        let state: SessionActivityState = if isInternal {
            .background
        } else if document["killPending"] == .bool(true) {
            .ending
        } else {
            isWaiting ? .waiting : .active
        }
        var percent: Double?
        if let done = document["progress"]?["done"]?.amount, let total = document["progress"]?["total"]?.amount, total > 0 {
            percent = 100 * done / total
        }
        let plan = document["planSummary"]?.words
        // Such a cursor stays open and waits for new documents, which reads
        // as a scan of the collection that never ends
        // (https://www.mongodb.com/docs/manual/core/tailable-cursors/).
        let waitsForMore = ["tailable", "awaitData"].contains { document["cursor"]?[$0] == .bool(true) }
        let precise: Double? = document["microsecs_running"]?.amount.map { $0 / 1_000_000 }
        let age: Double? = precise ?? document["secs_running"]?.amount
        let detail = OperationDetail(
            collection: collection.hasPrefix("$cmd") ? "" : String(collection),
            readsWholeCollection: waitsForMore ? nil : plan.map { $0.contains("COLLSCAN") }, planSummary: plan, isIndexBuild: isIndexBuild,
            mayGoOnOnShards: isRouter && !isRead(kind, command)
        )
        return SessionSnapshot(
            // A number is given to one operation only, until the server
            // starts again and the connection is lost.
            key: ServerSessionKey(id: ServerSessionID(text: id), start: connection?.text ?? ""),
            user: user, database: String(database), clientAddress: document["client"]?.words, application: document["appName"]?.words,
            state: state, rawState: kind, query: text(of: shown), statementAge: age.flatMap { Duration(serverSeconds: $0) },
            wait: isWaiting ? "lock" : nil, waitsForLock: isWaiting,
            progress: ActivityProgress(percent: percent, step: step.isEmpty ? nil : step),
            ownRole: connection.flatMap { ownConnections[$0] }, operation: detail
        )
    }

    /// The drivers of all clients keep such a request waiting on the server
    /// to hear of changes in its state
    /// (https://github.com/mongodb/specifications/blob/master/source/server-discovery-and-monitoring/server-monitoring.md).
    private static func isWatching(_ command: BerryDocument) -> Bool {
        command["hello"] != nil || command["isMaster"] != nil || command["ismaster"] != nil
    }

    /// The commands that change nothing
    /// (https://www.mongodb.com/docs/manual/reference/command/). An unknown
    /// one counts as a write.
    private static let reads: Set<String> = [
        "find", "aggregate", "count", "distinct", "getMore", "explain", "listCollections", "listIndexes", "listDatabases",
        "dbStats", "dbstats", "collStats", "collstats", "dataSize", "dbHash", "dbhash", "serverStatus", "currentOp", "ping",
    ]

    /// A command is named by its first field.
    private static func isRead(_ kind: String, _ command: BerryDocument) -> Bool {
        guard case .object(let fields) = command, let name = fields.first?.0, name != "$truncated" else {
            return ["query", "getmore"].contains(kind)
        }
        guard reads.contains(name), case .array(let stages)? = command["pipeline"] else { return reads.contains(name) }
        return !stages.contains { $0["$out"] != nil || $0["$merge"] != nil }
    }

    /// What every driver adds to a command, which tells nothing about it.
    private static let envelope: Set<String> = [
        "$db", "lsid", "$clusterTime", "$readPreference", "$audit", "$client", "$configServerState", "$configTime", "$topologyTime",
        "apiVersion", "txnNumber",
    ]

    /// The beginning of a long one, as on the other engines: the list is read
    /// every few seconds.
    ///
    /// The server takes out the password of a `createUser` and an
    /// `updateUser` itself (observed on 7.0.50 and 9.0.9).
    private static func text(of command: BerryDocument) -> String {
        guard case .object(let fields) = command, !fields.isEmpty else { return "" }
        // A long command is cut by the server too, and is a text then.
        let text = command["$truncated"]?.words ?? ExtendedJSON.text(.object(fields.filter { !envelope.contains($0.0) }))
        return text.count > 4_000 ? text.prefix(4_000) + "…" : text
    }
}

private extension BerryDocument {
    var words: String? {
        guard case .string(let text) = self else { return nil }
        return text
    }

    var amount: Double? {
        if case .double(let value) = self { return value }
        return integer.map(Double.init)
    }
}
