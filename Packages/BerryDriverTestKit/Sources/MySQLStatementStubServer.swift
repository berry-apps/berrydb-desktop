import Foundation
import NIOCore
import NIOPosix

/// A MySQL server that runs statements as far as a cancel can tell: it
/// answers logins, prepares and executes statements that return nothing,
/// lists what each session runs, and takes `KILL QUERY`. A stage can be
/// held, so a test places a cancel at a point that lasts microseconds on a
/// real server.
///
/// It follows what MySQL and MariaDB do with a cancel: a KILL ends only the
/// statement being executed when it arrives, and one that arrives between
/// the prepare and the execute, or that the prepare does not notice, ends
/// nothing.
///
/// A statement runs until it is killed or `endStatements()` is called; one
/// whose text holds the word `short` ends at once. One whose text holds the
/// word `many` returns `manyRows` rows of an `id`, counted from 1, and a
/// text of 100 characters, written as fast as the client takes them. One of
/// `longRow(payload:interrupted:)` ends at once, with rows, and one of
/// `manyThenLongRow(payload:)` is a `many` statement with a longer last row.
///
/// A payload of 0xFFFFFF bytes or more travels in several packets, both ways
/// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_packets.html).
/// The stub refuses packets out of order with error 1156 as MySQL does.
public final class MySQLStatementStubServer: Sendable {
    public enum Stage: Hashable, Sendable {
        /// The server has the statement and prepares it. The session is
        /// listed as running it.
        case prepare
        /// The statement is prepared, or was refused by the prepare and is
        /// sent as text, and the command that runs it has not reached the
        /// server. The session is listed as idle.
        case execute
        /// A KILL was sent and has not reached the server.
        case kill
        /// `SELECT DATABASE()` was sent and is not answered yet.
        case currentDatabase
    }

    public struct Observed: Sendable {
        /// Logins received, refused ones included.
        public var logins = 0
        public var openSessions = 0
        /// The text of each statement received to prepare.
        public var prepared: [String] = []
        /// The text of each statement that began to run.
        public var executed: [String] = []
        public var processListReads = 0
        /// Counted when received, before `Stage.kill` holds them.
        public var kills = 0
        /// Statements a KILL ended.
        public var killed = 0
        /// Rows of `many` statements written so far, which the client may not
        /// have read yet.
        public var rowsWritten = 0
        /// Prepared statements the client closed, which MySQLNIO does once
        /// it has read a statement's answer to its end.
        public var statementsClosed = 0
        /// How many commands each stage has held so far.
        public var held: [Stage: Int] = [:]
        /// The length of the last COM_STMT_EXECUTE, which carries the bound
        /// values.
        public var lastExecuteLength = 0
        /// Commands refused because their packets were out of order.
        public var outOfOrder = 0
        /// The text of each COMMIT and ROLLBACK, refused ones included.
        public var endings: [String] = []
        /// The text of each statement that asked for a definition.
        public var definitions: [String] = []
        /// How often `@@SESSION.sql_mode` was asked for.
        public var modeReads = 0
        /// How often the sum that `commentSum` answers was asked for.
        public var commentSums = 0
    }

    /// A statement answered with two rows of one text column. The packet
    /// payload of the first is exactly `length` bytes long and holds
    /// `longValue(length:)`; the second holds `after`. An `interrupted` one
    /// ends as a KILL ends it, with error 1317.
    public static func longRow(payload length: Int, interrupted: Bool = false) -> String {
        "\(StubSession.longRowPrefix)\(length)\(interrupted ? StubSession.interruptedSuffix : "")"
    }

    /// A `many` statement with one row more, whose packet payload is exactly
    /// `length` bytes long and whose text is
    /// `longValue(length: longValueLength(payload: length - 4, asText: false))`.
    public static func manyThenLongRow(payload length: Int) -> String {
        "\(StubSession.manyThenLongPrefix)\(length)"
    }

    /// A statement whose result begins with `count` as its number of columns.
    /// The columns and one row follow when there are 1 to 65535, and the
    /// answer to a prepare then has one parameter and these columns. A text
    /// statement that holds this text anywhere is answered the same.
    public static func result(announcingColumns count: UInt64) -> String {
        "\(StubSession.columnsPrefix)\(count)"
    }

    /// Where `result(announcingLength:of:)` has its length.
    public enum LengthOwner: String, Sendable {
        case columnName, firstValue, middleValue, lastValue

        public static let values: [LengthOwner] = [.firstValue, .middleValue, .lastValue]
    }

    /// A statement whose result has a length of `length` bytes with nothing
    /// of that length behind it. The name of a column ends the answer there.
    /// A value is one of the second of three rows, each with three texts `v`
    /// otherwise, and the result goes on to its end.
    public static func result(announcingLength length: UInt64, of owner: LengthOwner) -> String {
        "\(StubSession.lengthPrefix)\(length) \(owner.rawValue)"
    }

    /// The first `length` bytes of a text that repeats every 31 bytes, so a
    /// piece that is missing, doubled or out of place shows.
    public static func longValue(length: Int) -> String {
        let period = "0123456789abcdefghijklmnopqrstu"
        let whole = ByteBuffer(string: String(repeating: period, count: length / period.utf8.count + 1))
        return whole.getString(at: 0, length: length)!
    }

    /// The length of the value in the first row of
    /// `longRow(payload:interrupted:)`, which is shorter than the payload by
    /// what frames it: its own length in front, 4 bytes or 9 from 2^24 on
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_basic_dt_integers.html),
    /// and in a prepared statement's row a zero and the bitmap of NULLs.
    public static func longValueLength(payload: Int, asText: Bool) -> Int {
        let rest = payload - (asText ? 0 : 2)
        return rest - 4 < 1 << 24 ? rest - 4 : rest - 9
    }

    public let port: Int
    private let channel: Channel
    private let model: StubModel

    /// With `refusesPrepare` every prepare fails with error 1295, as for a
    /// statement the prepared-statement protocol does not support. With
    /// `refusesLongEndings` a COMMIT or ROLLBACK of more than that word fails
    /// with error 1064, as for a server that does not know the rest.
    /// `maxAllowedPacket` and `version` are only what the server says when
    /// asked. With a `sqlMode` it knows the mode of the session, which
    /// `SET SESSION sql_mode = '...'` changes, and answers SHOW CREATE TABLE
    /// with `definition`. `commentSum` is its answer to a sum with parts in
    /// comments that only some servers run.
    public init(
        refusesPrepare: Bool = false, refusesLongEndings: Bool = false, manyRows: Int = 0, maxAllowedPacket: Int = 64 << 20,
        version: String = "8.4.13", sqlMode: String? = nil, commentSum: String = "3"
    ) async throws {
        // One loop for every connection, so the model needs no lock.
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let model = StubModel(
            loop: loop, refusesPrepare: refusesPrepare, refusesLongEndings: refusesLongEndings, manyRows: manyRows,
            maxAllowedPacket: maxAllowedPacket, version: version, sqlMode: sqlMode, commentSum: commentSum)
        self.model = model
        channel = try await ServerBootstrap(group: loop)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(StubSession(model: model))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress?.port ?? 0
    }

    /// Of the one table it has.
    public static let definition = "CREATE TABLE `t` (\n  `born` date DEFAULT NULL\n) ENGINE=InnoDB"

    public func observed() async throws -> Observed {
        let model = model
        return try await model.loop.submit { model.observed }.get()
    }

    /// Polls within `hangLimit`, so a condition that never holds fails the
    /// test instead of stalling it.
    public func wait(until condition: @escaping @Sendable (Observed) -> Bool) async throws {
        let deadline = ContinuousClock.now + hangLimit
        while try await !condition(observed()) {
            guard ContinuousClock.now < deadline else { throw DeadlinePassed(limit: hangLimit) }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    public func hold(_ stage: Stage) async throws {
        let model = model
        try await model.loop.submit { model.hold(stage) }.get()
    }

    public func release(_ stage: Stage) async throws {
        let model = model
        try await model.loop.submit { model.release(stage) }.get()
    }

    /// Refuses the next `count` logins with error `code`, by default 1040,
    /// that of a server at its connection limit.
    public func refuseLogins(_ count: Int, code: UInt16 = 1040) async throws {
        let model = model
        try await model.loop.submit {
            model.loginsToRefuse = count
            model.loginRefusal = code
        }.get()
    }

    /// Ends every running statement as if it had finished by itself.
    public func endStatements() async throws {
        let model = model
        try await model.loop.submit { model.endStatements() }.get()
    }

    /// Lets every held command go, ends every statement and every later one
    /// at once, and stops listening. MySQLNIO 1.10.0 stops a debug build
    /// when a connection closes during a prepared statement ("Statement not
    /// closed", `MySQLQueryCommand`), so a test calls this before it closes
    /// its connection.
    public func stop() async throws {
        let model = model
        try await model.loop.submit { model.drain() }.get()
        try? await channel.close()
    }
}

/// What the server knows. Used on `loop` only.
private final class StubModel: @unchecked Sendable {
    let loop: EventLoop
    let refusesPrepare: Bool
    let refusesLongEndings: Bool
    let manyRows: Int
    let maxAllowedPacket: Int
    let version: String
    var sqlMode: String?
    let commentSum: String
    var observed = MySQLStatementStubServer.Observed()
    var loginsToRefuse = 0
    var loginRefusal: UInt16 = 1040
    private var draining = false
    private var holding: [MySQLStatementStubServer.Stage: [() -> Void]] = [:]
    private var sessions: [Int: StubSession] = [:]
    private var lastID = 0

    init(
        loop: EventLoop, refusesPrepare: Bool, refusesLongEndings: Bool, manyRows: Int, maxAllowedPacket: Int, version: String,
        sqlMode: String?, commentSum: String
    ) {
        self.loop = loop
        self.refusesPrepare = refusesPrepare
        self.refusesLongEndings = refusesLongEndings
        self.manyRows = manyRows
        self.maxAllowedPacket = maxAllowedPacket
        self.version = version
        self.sqlMode = sqlMode
        self.commentSum = commentSum
    }

    /// Whether `sql` sets the mode of a server that has one.
    func setsMode(_ sql: String) -> Bool {
        let head = "SET SESSION sql_mode = '"
        guard sqlMode != nil, sql.hasPrefix(head) else { return false }
        sqlMode = String(sql.dropFirst(head.count).prefix { $0 != "'" })
        return true
    }

    func open(_ session: StubSession) -> Int {
        lastID += 1
        sessions[lastID] = session
        observed.openSessions += 1
        return lastID
    }

    func close(_ id: Int) {
        if sessions.removeValue(forKey: id) != nil { observed.openSessions -= 1 }
    }

    func session(_ id: Int) -> StubSession? { sessions[id] }

    func hold(_ stage: MySQLStatementStubServer.Stage) {
        if holding[stage] == nil { holding[stage] = [] }
    }

    func release(_ stage: MySQLStatementStubServer.Stage) {
        for step in holding.removeValue(forKey: stage) ?? [] { step() }
    }

    /// Runs `step` now, or once `stage` is released when it is held.
    func reach(_ stage: MySQLStatementStubServer.Stage, _ step: @escaping () -> Void) {
        guard holding[stage] != nil else { return step() }
        holding[stage]?.append(step)
        observed.held[stage, default: 0] += 1
    }

    func endsAtOnce(_ sql: String) -> Bool { draining || sql.contains("short") }

    func endStatements() {
        for session in sessions.values { session.endStatement() }
    }

    func drain() {
        draining = true
        for stage in Array(holding.keys) { release(stage) }
        endStatements()
    }
}

/// One client's connection.
private final class StubSession: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let model: StubModel
    private var id = 0
    private var channel: Channel?
    private var buffered = ByteBuffer()
    /// The parts of a command that arrived so far, and the number the next
    /// one must have.
    private var received: ByteBuffer?
    private var nextNumber: UInt8 = 0
    private var loggedIn = false
    private var preparedText = ""
    /// The text the process list shows; nil while the session is idle.
    private(set) var listed: String?
    private var executing = false
    /// The last `id` written of a `many` statement; nil for any other.
    private var lastRow: Int?
    /// The row that ends a `manyThenLongRow(payload:)` statement.
    private var lastLongRow: [[UInt8]] = []

    init(model: StubModel) { self.model = model }

    func channelActive(context: ChannelHandlerContext) {
        channel = context.channel
        id = model.open(self)
        context.writeAndFlush(
            wrapOutboundOut(mysqlGreeting(allocator: context.channel.allocator, offersTLS: false)), promise: nil
        )
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        model.close(id)
        channel = nil
        context.fireChannelInactive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var bytes = unwrapInboundIn(data)
        buffered.writeBuffer(&bytes)
        // A packet is a 3-byte little-endian payload length, a sequence
        // number, then the payload.
        while let header = buffered.getInteger(at: buffered.readerIndex, endianness: .little, as: UInt32.self) {
            let length = Int(header & 0xFF_FFFF)
            guard buffered.readableBytes >= 4 + length else { return }
            buffered.moveReaderIndex(forwardBy: 4)
            let part = buffered.readSlice(length: length)!
            if loggedIn { receive(part, number: UInt8(header >> 24)) } else { login() }
        }
    }

    /// The first packet of a command has the number 0, and one of 0xFFFFFF
    /// bytes is not the last.
    private func receive(_ part: ByteBuffer, number: UInt8) {
        guard number == nextNumber else {
            model.observed.outOfOrder += 1
            received = nil
            nextNumber = 0
            return send([Self.error(1156, "Got packets out of order")])
        }
        let isLast = part.readableBytes < Self.longestPacket
        var part = part
        var payload = received ?? ByteBuffer()
        received = nil
        payload.writeBuffer(&part)
        guard isLast else {
            received = payload
            nextNumber = number &+ 1
            return
        }
        nextNumber = 0
        command(&payload)
    }

    private func login() {
        loggedIn = true
        model.observed.logins += 1
        guard model.loginsToRefuse == 0 else {
            model.loginsToRefuse -= 1
            send([Self.error(model.loginRefusal, "Login refused")], from: 2)
            channel?.close(promise: nil)
            return
        }
        send([Self.ok], from: 2)
    }

    /// The command bytes are those of
    /// https://dev.mysql.com/doc/dev/mysql-server/latest/my__command_8h.html.
    private func command(_ payload: inout ByteBuffer) {
        switch payload.readInteger(as: UInt8.self) {
        case 0x01: channel?.close(promise: nil)
        case 0x03: query(payload.readString(length: payload.readableBytes) ?? "")
        case 0x16: prepare(payload.readString(length: payload.readableBytes) ?? "")
        case 0x17:
            model.observed.lastExecuteLength = payload.readableBytes + 1
            execute(preparedText, asText: false)
        case 0x19: model.observed.statementsClosed += 1
        default: break
        }
    }

    private func prepare(_ sql: String) {
        model.observed.prepared.append(sql)
        listed = sql
        model.reach(.prepare) { [self] in
            listed = nil
            guard !model.refusesPrepare else {
                return send([Self.error(1295, "This command is not supported in the prepared statement protocol yet")])
            }
            preparedText = sql
            // COM_STMT_PREPARE_OK: status 0, statement 1, the columns, the
            // parameters, a filler and no warnings.
            guard let count = Self.announcedColumns(sql), let columns = UInt16(exactly: count), columns > 0 else {
                return send([[0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]])
            }
            let answer: [UInt8] = [0, 1, 0, 0, 0, UInt8(columns & 0xFF), UInt8(columns >> 8), 1, 0, 0, 0, 0]
            let definitions = Array(repeating: Self.column("c"), count: Int(columns))
            send([answer, Self.column("?")] + definitions)
        }
    }

    private func execute(_ sql: String, asText: Bool) {
        model.reach(.execute) { [self] in
            model.observed.executed.append(sql)
            if model.setsMode(sql) { return send([Self.ok]) }
            if sql.hasPrefix(Self.longRowPrefix) {
                let interrupted = sql.hasSuffix(Self.interruptedSuffix)
                let digits = sql.dropFirst(Self.longRowPrefix.count).prefix(while: \.isNumber)
                return send(Self.longRow(payload: Int(digits)!, asText: asText, interrupted: interrupted))
            }
            if let count = Self.announcedColumns(sql) {
                return send(Self.result(announcingColumns: count, asText: asText))
            }
            if sql.hasPrefix(Self.lengthPrefix) {
                let words = sql.dropFirst(Self.lengthPrefix.count).split(separator: " ")
                let owner = MySQLStatementStubServer.LengthOwner(rawValue: String(words[1]))!
                return send(Self.result(announcingLength: UInt64(words[0])!, of: owner, asText: asText))
            }
            listed = sql
            executing = true
            // Not searched for in a long statement, as in `query`: the search
            // would hold the event loop, which every test shares.
            if sql.utf8.count < Self.longestSearched, sql.contains("many") {
                lastRow = 0
                lastLongRow = sql.hasPrefix(Self.manyThenLongPrefix)
                    ? [Self.binaryRow(model.manyRows + 1, payload: Int(sql.dropFirst(Self.manyThenLongPrefix.count))!)] : []
                send([[2], Self.column("id", type: 0x03, characterSet: 63), Self.column("filler")])
                writeRows()
            }
            if model.endsAtOnce(sql) { endStatement() }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        writeRows()
        context.fireChannelWritabilityChanged()
    }

    /// Writes rows until the client stops taking them, and the end of the
    /// result after the last one.
    private func writeRows() {
        while executing, let last = lastRow, let channel, channel.isWritable {
            let next = min(last + 200, model.manyRows)
            model.observed.rowsWritten += next - last
            lastRow = next
            let rows = (last..<next).map { Self.binaryRow($0 + 1) }
            // With the last rows, so that a client can read both at once.
            if next == model.manyRows { finish(with: rows + lastLongRow + [Self.endOfRows]) } else { send(rows) }
        }
    }

    func endStatement() { finish(with: [lastRow == nil ? Self.ok : Self.endOfRows]) }

    private func finish(with answer: [[UInt8]]) {
        guard executing else { return }
        executing = false
        listed = nil
        lastRow = nil
        send(answer)
    }

    /// The statements the driver sends as text on its own behalf, and any
    /// other text as a statement to run.
    private func query(_ sql: String) {
        // Not searched for the driver's own texts, which are short: that takes
        // a second for a statement of 32 MB in a debug build.
        guard sql.utf8.count < Self.longestSearched else { return execute(sql, asText: true) }
        // A side connection's comment changes nothing about what is asked.
        let purpose = sql.hasPrefix("/* BerryDB") ? sql.range(of: "*/ ")?.upperBound : nil
        let sql = String(sql[(purpose ?? sql.startIndex)...])
        if sql.contains("CONNECTION_ID()") {
            send(Self.row(String(id)))
        } else if sql.contains("PROCESSLIST") {
            model.observed.processListReads += 1
            send(Self.row(target(of: sql)?.listed.map { String($0.prefix(1)) }))
        } else if sql.hasPrefix("KILL QUERY") {
            model.observed.kills += 1
            model.reach(.kill) { [self] in
                if let target = target(of: sql), target.executing {
                    model.observed.killed += 1
                    target.finish(with: [Self.error(1317, "Query execution was interrupted")])
                }
                send([Self.ok])
            }
        } else if sql == "SELECT DATABASE()" {
            model.reach(.currentDatabase) { [self] in send(Self.row("berry")) }
        } else if sql == "SELECT VERSION()" {
            send(Self.row(model.version))
        } else if sql == "SELECT @@max_allowed_packet" {
            send(Self.row(String(model.maxAllowedPacket)))
        } else if let mode = model.sqlMode, sql == "SELECT @@SESSION.sql_mode" {
            model.observed.modeReads += 1
            send(Self.row(mode))
        } else if model.sqlMode != nil, sql.hasPrefix("SELECT 1 /*!") {
            model.observed.commentSums += 1
            send(Self.row(model.commentSum))
        } else if model.sqlMode != nil, sql == "SELECT @@SESSION.explicit_defaults_for_timestamp" {
            send(Self.row("1"))
        } else if model.sqlMode != nil, sql.contains("SHOW CREATE TABLE") {
            model.observed.definitions.append(sql)
            let row = Self.text("t") + Self.text(MySQLStatementStubServer.definition)
            send([[2], Self.column("Table"), Self.column("Create Table"), row, Self.endOfRows])
        } else if model.setsMode(sql) {
            send([Self.ok])
        } else if let count = Self.announcedColumns(sql) {
            send(Self.result(announcingColumns: count, asText: true))
        } else if ["COMMIT", "ROLLBACK"].contains(where: sql.hasPrefix) {
            model.observed.endings.append(sql)
            let isRefused = model.refusesLongEndings && sql.contains(" ")
            send([isRefused ? Self.error(1064, "You have an error in your SQL syntax") : Self.ok])
        } else if ["SET ", "START "].contains(where: sql.hasPrefix) {
            send([Self.ok])
        } else {
            execute(sql, asText: true)
        }
    }

    /// The session whose connection ID ends `sql`.
    private func target(of sql: String) -> StubSession? {
        sql.split(separator: " ").last.flatMap { Int($0) }.flatMap { model.session($0) }
    }

    /// Writes `payloads` as packets numbered from `sequence`, which is 1 for
    /// the answer to a command. One of 0xFFFFFF bytes or more takes several,
    /// the last of them shorter than that and empty when nothing is left.
    private func send(_ payloads: [[UInt8]], from sequence: UInt8 = 1) {
        guard let channel else { return }
        var buffer = channel.allocator.buffer(capacity: 256)
        var number = sequence
        for payload in payloads {
            var rest = payload[...]
            var isLast = false
            while !isLast {
                let part = rest.prefix(Self.longestPacket)
                rest = rest.dropFirst(part.count)
                isLast = part.count < Self.longestPacket
                // The length takes the low three bytes, the packet's number
                // the fourth.
                buffer.writeInteger(UInt32(part.count) | UInt32(number) << 24, endianness: .little)
                buffer.writeBytes(part)
                number &+= 1
            }
        }
        channel.writeAndFlush(buffer, promise: nil)
    }

    /// No affected rows, no insert id, SERVER_STATUS_AUTOCOMMIT, no
    /// warnings.
    private static let ok: [UInt8] = [0x00, 0, 0, 0x02, 0x00, 0x00, 0x00]

    private static func error(_ code: UInt16, _ message: String) -> [UInt8] {
        var payload: [UInt8] = [0xFF, UInt8(code & 0xFF), UInt8(code >> 8)]
        payload += Array("#HY000\(message)".utf8)
        return payload
    }

    /// A text result of one row with one VARCHAR column; NULL for nil. An
    /// EOF packet follows the row only, as with CLIENT_DEPRECATE_EOF, which
    /// is how MySQLNIO 1.10.0 reads every result.
    private static func row(_ value: String?) -> [[UInt8]] {
        [[1], column("id"), value.map(text) ?? [0xFB], endOfRows]
    }

    static let columnsPrefix = "SELECT columns "
    static let lengthPrefix = "SELECT length "

    private static func announcedColumns(_ sql: String) -> UInt64? {
        guard sql.utf8.count < longestSearched, let start = sql.range(of: columnsPrefix)?.upperBound else { return nil }
        return UInt64(sql[start...].prefix(while: \.isNumber))
    }

    /// The marker 0xFE goes before a number of eight bytes.
    private static func eightByteNumber(_ number: UInt64) -> [UInt8] {
        let bytes: [UInt8] = (0..<8).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) }
        return [0xFE] + bytes
    }

    /// The zero and the bitmap of NULLs in front of a prepared statement's
    /// row without a NULL. The bitmap has two more bits than columns.
    private static func rowHead(columns: Int, asText: Bool) -> [UInt8] {
        asText ? [] : Array(repeating: 0, count: 1 + (columns + 9) / 8)
    }

    private static func result(announcingColumns count: UInt64, asText: Bool) -> [[UInt8]] {
        let header = eightByteNumber(count)
        guard (1...0xFFFF).contains(count) else { return [header] }
        let columns = Array(repeating: column("c"), count: Int(count))
        let values = Array(repeating: text("v"), count: Int(count)).flatMap { $0 }
        let row = rowHead(columns: Int(count), asText: asText) + values
        return [header] + columns + [row, endOfRows]
    }

    private static func result(
        announcingLength length: UInt64, of owner: MySQLStatementStubServer.LengthOwner, asText: Bool
    ) -> [[UInt8]] {
        switch owner {
        case .columnName:
            // The name comes after the catalog, the schema and two tables.
            let start = text("def") + [0, 0, 0]
            return [[1], start + eightByteNumber(length)]
        case .firstValue, .middleValue, .lastValue:
            let head = rowHead(columns: 3, asText: asText)
            var values = Array(repeating: text("v"), count: 3)
            let whole = head + values.flatMap { $0 }
            // Before a shorter length the marker is 0xFD, and three bytes follow.
            let isShort = length < 1 << 24
            let number = isShort ? [0xFD] + eightByteNumber(length)[1...3] : eightByteNumber(length)
            values[MySQLStatementStubServer.LengthOwner.values.firstIndex(of: owner)!] = number
            let broken = head + values.flatMap { $0 }
            return [[3], column("a"), column("b"), column("c"), whole, broken, whole, endOfRows]
        }
    }

    static let longRowPrefix = "SELECT long_row "
    static let manyThenLongPrefix = "SELECT many_rows_then_long "
    static let interruptedSuffix = " interrupted"
    private static let longestPacket = 0xFF_FFFF
    /// Bytes of a statement up to which it is searched for the words that
    /// ask for something of the server.
    private static let longestSearched = 10_000

    /// The answer to `MySQLStatementStubServer.longRow(payload:interrupted:)`.
    private static func longRow(payload length: Int, asText: Bool, interrupted: Bool) -> [[UInt8]] {
        let valueLength = MySQLStatementStubServer.longValueLength(payload: length, asText: asText)
        let head = rowHead(columns: 1, asText: asText)
        let long = head + longText(length: valueLength)
        precondition(long.count == length, "no text value makes a payload of \(length) bytes")
        let end = interrupted ? error(1317, "Query execution was interrupted") : endOfRows
        return [[1], column("id"), long, head + text("after"), end]
    }

    /// `longValue(length:)` after its length. The marker 0xFD goes before a
    /// length of three bytes, 0xFE before one of eight.
    private static func longText(length: Int) -> [UInt8] {
        let number = eightByteNumber(UInt64(length))
        let framed: [UInt8] = length < 1 << 24 ? [0xFD] + number[1...3] : number
        return framed + Array(MySQLStatementStubServer.longValue(length: length).utf8)
    }

    private static let endOfRows: [UInt8] = [0xFE, 0, 0, 0x02, 0x00]

    /// Catalog, schema, table, original table, name and original name, each
    /// after its length, then 12 bytes: character set, length, type, flags,
    /// decimals and a filler
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_com_query_response_text_resultset_column_definition.html).
    /// A VARCHAR in utf8mb3 unless told otherwise.
    private static func column(_ name: String, type: UInt8 = 0xFD, characterSet: UInt8 = 0x21) -> [UInt8] {
        var column: [UInt8] = []
        for part in ["def", "", "", "", name, ""] { column += text(part) }
        return column + [0x0C, characterSet, 0, 0xFF, 0, 0, 0, type, 0, 0, 0, 0, 0]
    }

    /// A row of a `many` statement in the binary protocol: a zero byte, a
    /// bitmap with no NULL, the `id` in four bytes and the text
    /// (https://dev.mysql.com/doc/dev/mysql-server/latest/page_protocol_binary_resultset.html).
    private static func binaryRow(_ id: Int) -> [UInt8] {
        let number = (0..<4).map { UInt8(truncatingIfNeeded: id >> (8 * $0)) }
        return [0, 0] + number + filler
    }

    private static func binaryRow(_ id: Int, payload length: Int) -> [UInt8] {
        let head = binaryRow(id).dropLast(filler.count)
        // What is left for the value is that of a `longRow` row 4 bytes
        // shorter, the length of the `id`.
        let row = head + longText(length: MySQLStatementStubServer.longValueLength(payload: length - 4, asText: false))
        precondition(row.count == length, "no text value makes a payload of \(length) bytes")
        return Array(row)
    }

    private static let filler = text(String(repeating: "x", count: 100))

    /// A string after its length, for one shorter than 251 bytes.
    private static func text(_ string: String) -> [UInt8] {
        [UInt8(string.utf8.count)] + Array(string.utf8)
    }
}
