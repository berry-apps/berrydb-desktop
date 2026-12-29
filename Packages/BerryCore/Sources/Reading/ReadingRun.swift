import BerryDriverKit
import Foundation

/// One reading from its start to its end, with all that it has found.
struct ReadingRun {
    /// The time of the whole reading is used up. A smaller part would not help.
    private struct OutOfTime: Error {}

    private let reading: TableReading
    private let way: ReadingWay
    private let limits: ReadingLimits
    private let session: Session
    private let connection: ReadingConnection
    private let news: ReadingNews
    private let clock: ReadingClock
    private let start: Duration

    private var tally: ReadingTally
    private var coverage = ReadingTally.Coverage.beginning
    private var estimate: Int64?
    private var began: Date?
    private var ended: Date?
    private var notes: [ReadingCost.Note] = []

    /// Of a reading in parts, where the next one begins. Nil before the first.
    private var place: ReadingMark.Place?
    private var table: TableIdentity?
    /// The rows that an earlier run has read.
    private var rowsBefore: Int64 = 0
    private var size = ReadingLimits.firstPart
    private var largest = ReadingLimits.largestPart
    /// Whether there is no place to go on from: the server refused the very
    /// part that this run began with and would do so each time, or the rows of
    /// the last part are counted and none can begin after them.
    private var isStuck = false
    /// The time of the statements of this run.
    private var busy: Duration = .zero

    init(
        _ reading: TableReading, as way: ReadingWay, within limits: ReadingLimits, on session: Session,
        by connection: ReadingConnection, telling news: ReadingNews, clock: ReadingClock
    ) {
        self.reading = reading
        self.way = way
        self.limits = limits
        self.session = session
        self.connection = connection
        self.news = news
        self.clock = clock
        start = clock.now()
        tally = ReadingTally(for: reading.measures)
    }

    /// Never throws: what was read until a failure stays.
    mutating func result(from mark: ReadingMark?) async -> ReadingResult {
        if way == .parts, let mark, let progress = mark.progress, progress.reading == reading { goOn(from: mark.place, progress) }
        news.tell(result(nil))
        var end: ReadingResult.End
        do {
            end = try await read()
        } catch {
            end = .early(Self.reason(for: error, isCancelled: Task.isCancelled))
        }
        switch await haveRowsMoved(at: end) {
        case true?: end = startOver()
        case false?: break
        // "At least" would be too much where a row can be counted twice.
        case nil: coverage = .sample(.first)
        }
        return result(end)
    }

    private mutating func goOn(from place: ReadingMark.Place, _ progress: ReadingProgress) {
        self.place = place
        table = progress.table
        tally = progress.tally
        rowsBefore = tally.rows
        (began, ended) = (progress.began, progress.ended)
        (size, largest) = (progress.nextPart, progress.largestPart)
    }

    private mutating func read() async throws -> ReadingResult.End {
        let (reading, session, connection) = (self.reading, self.session, self.connection)
        let found = try await whenFree { try await ReadableTable.read(for: reading, of: session, on: connection) }
        estimate = found.rows
        if began == nil { began = clock.date() }
        switch way {
        case .whole:
            coverage = .wholeTable
            let whole = try self.statements(of: found, by: found.key).whole(of: found.rows)
            try await add(whole)
            return .finished
        case .sample(let rows):
            try await readSample(of: rows, from: found)
            return .finished
        case .parts:
            return try await readParts(of: found)
        }
    }

    private func statements(of table: ReadableTable, by key: ReadingKey?) throws -> ReadingStatements {
        try ReadingStatements(
            reading, columns: table.columns, key: key, dialect: session.dialect, driver: session.config.driver
        )
    }

    // MARK: A sample

    private mutating func readSample(of rows: Int, from table: ReadableTable) async throws {
        let statements = try self.statements(of: table, by: table.key)
        let rows = Int(min(Int64(rows), limits.mostRows ?? .max))
        // The servers take no sample of a view.
        let estimate = table.isStored ? table.rows : nil
        var span: ClosedRange<Int64>?
        if table.takesParameters, statements.sample(rows: rows, of: estimate).kind != .first, let ends = statements.span() {
            let row = try await self.rows(ends).rows.first ?? []
            if let first = row.integer(0), let last = row.integer(1), first <= last { span = first...last }
        }
        let sample = statements.sample(rows: rows, of: estimate, between: span)
        coverage = .sample(sample.kind)
        // Each begins with its numbers, and its lists follow.
        var groups: [[ReadingStatement]] = []
        for statement in sample.statements {
            if case .totals = statement.answer { groups.append([]) }
            if !groups.isEmpty { groups[groups.count - 1].append(statement) }
        }
        for (index, group) in groups.enumerated() {
            let before = busy
            try await add(group)
            news.tell(result(nil))
            if index < groups.count - 1 { try await rest(after: busy - before) }
        }
        // There were no more rows than these.
        if sample.kind == .first, tally.rows < rows { coverage = .wholeTable }
    }

    // MARK: Parts

    private mutating func readParts(of found: ReadableTable) async throws -> ReadingResult.End {
        if let table, !table.isStill(found) { return startOver() }
        guard found.takesParameters, let key = table?.key ?? found.keyToStart else { return .notInParts(try await cost()) }
        if table == nil { table = TableIdentity(columns: found.columns, key: key, places: found.places) }
        let statements = try self.statements(of: found, by: key)
        let piecesBefore = tally.pieces

        var isPlanKnown = false, isSmaller = false, isRetried = false
        while true {
            let left = (limits.mostRows ?? .max) - (tally.rows - rowsBefore)
            guard left > 0 else { return try await haveRowsMoved() ? startOver() : .rowLimit }
            let asked = Int(min(Int64(min(size, largest)), left))
            let before = busy
            do {
                let after = place.map { ReadingMark(place: $0) }
                let end = try await self.end(ofPart: asked, after: after, in: statements)
                let part = statements.part(size: asked, after: after, upTo: end.mark)
                if let after, !isPlanKnown {
                    let toCheck = statements.toCheck(size: asked, after: after, upTo: end.mark)
                    let plan = try await self.plan(of: toCheck, rows: asked)
                    switch plan {
                    case .seeks: break
                    case .notShown: notes = [.planNotShown]
                    case .readsParent where !isSmaller:
                        // The server may search the parent for fewer rows.
                        isSmaller = true
                        largest = max(asked / 4, 1)
                        continue
                    case .readsParent, .readsTable:
                        return .notInParts(try await cost().checked(by: plan))
                    }
                    isPlanKnown = true
                }
                let (piece, longest) = try await answers(to: part)
                let next: Result<ReadingMark?, any Error> = end.isInAnswer
                    ? Result { try statements.mark(from: piece.key) } : .success(end.mark)
                let isLast = if case .success(.none) = next { true } else { false }
                // The same rows would come again.
                if case .success(let mark?) = next, mark.place == place { throw ReadingStatements.Refusal.key }
                if isLast, try await haveRowsMoved() { return startOver() }
                take(piece)
                switch next {
                case .success(let mark): place = mark?.place ?? place
                case .failure(let error):
                    // From the place before, its rows would be counted twice.
                    isStuck = true
                    throw error
                }
                let endsTable = Self.table(of: end.mark?.place) != Self.table(of: after?.place)
                fit(asked, endsTable: endsTable, took: longest)
                isRetried = false
                if isLast {
                    coverage = .wholeTable
                    return .finished
                }
                news.tell(result(nil))
                try await rest(after: busy - before)
            } catch is SideReadTimedOut where !isRetried {
                isRetried = true
                size = max(asked / 4, 1)
                try await rest(after: busy - before)
            } catch ReadingStatements.Refusal.key {
                return .notInParts(try await cost().without([.parts], because: .noKey))
            } catch {
                // Not for a part that follows one that this run has read: the
                // next run may be luckier.
                if place != nil, tally.pieces == piecesBefore, !Task.isCancelled, Self.isOfStatement(error) { isStuck = true }
                throw error
            }
        }
    }

    /// `isInAnswer` when the answer of the part has the key of its last row.
    private mutating func end(
        ofPart size: Int, after mark: ReadingMark?, in statements: ReadingStatements
    ) async throws -> (mark: ReadingMark?, isInAnswer: Bool) {
        switch statements.end(ofPart: size, after: mark) {
        case .known(let end): return (end, false)
        case .inPart: return (nil, true)
        case .ask(let statement):
            guard let row = try await rows(statement).rows.first else { return (nil, false) }
            let end = try statements.mark(from: row)
            // The part would have no rows.
            if let end, end.place == mark?.place { throw ReadingStatements.Refusal.key }
            return (end, false)
        }
    }

    private func plan(of statements: [ReadingStatement], rows: Int) async throws -> PartPlan {
        var tables = [reading.table]
        for case .withoutParent(let key) in reading.measures { tables.append(key.parent) }
        let objects = tables.map { SchemaObject(kind: .table, name: $0.name, database: $0.database, catalog: $0.catalog) }
        let connection = self.connection
        var graphs: [PlanGraph?] = []
        for statement in statements {
            graphs.append(try await whenFree { try await connection.plan(statement, objects: objects) })
        }
        return PartPlan(of: graphs, rows: rows)
    }

    /// The next part is to take as long as its limit in time aims at. The
    /// size changes by no more than four times at once, since one part says
    /// little about the next. `endsTable` for a part that was cut at the end
    /// of a partition.
    private mutating func fit(_ asked: Int, endsTable: Bool, took: Duration) {
        // What was left of the most rows says nothing about the next run.
        guard asked >= min(size, largest) else { return }
        let factor = min(max(ReadingLimits.aim(for: session.config.driver) / max(took, .milliseconds(1)), 0.25), 4)
        // It can have few pages, and be fast for that alone.
        if factor > 1, endsTable { return }
        size = min(max(Int(Double(asked) * factor), 1), largest)
    }

    /// Which one of `PagesOfTable.parts` the next part is in.
    private static func table(of place: ReadingMark.Place?) -> Int {
        if case .page(let part, _)? = place { part } else { 0 }
    }

    /// What was read belongs to a table that is no longer there.
    private mutating func startOver() -> ReadingResult.End {
        tally = ReadingTally(for: reading.measures)
        (began, ended) = (nil, nil)
        return .tableChanged
    }

    /// Since the reading began. The parts can have read a row twice then, or
    /// not at all.
    private func haveRowsMoved() async throws -> Bool {
        guard let places = table?.places else { return false }
        let (reading, session, connection) = (self.reading, self.session, self.connection)
        return try await whenFree { try await places.now(of: reading.table, in: session, on: connection) } != places
    }

    /// The same for parts that end before the table does. Nil when nobody can
    /// tell: the connection is lost, or the server does not answer in time.
    /// The limit on rows and the end of the table have been looked at.
    private func haveRowsMoved(at end: ReadingResult.End) async -> Bool? {
        switch end {
        case .early, .notInParts: break
        case .finished, .rowLimit, .tableChanged: return false
        }
        guard way == .parts, tally.pieces > 0, let places = table?.places, places != .byKey else { return false }
        if end == .early(.connectionLost) { return nil }
        // In a task of its own, since that of a stopped reading is cancelled.
        return await boundedAnswer(within: connection.patience.forTheLastLook) { try? await haveRowsMoved() } ?? nil
    }

    /// Read again, since the ways that are left are offered with it.
    private func cost() async throws -> ReadingCost {
        let (reading, session, connection) = (self.reading, self.session, self.connection)
        return try await whenFree { try await reading.cost(on: session, by: connection) }
    }

    // MARK: Statements

    /// Reads one group of statements that have the same rows. In a sample or
    /// in one go the numbers stay when only a list fails.
    private mutating func add(_ statements: [ReadingStatement]) async throws {
        let piece = try await answers(to: statements).piece
        take(piece)
    }

    private mutating func take(_ piece: ReadingPiece) {
        tally.add(piece)
        ended = clock.date()
    }

    /// With the time of the longest statement.
    private mutating func answers(to statements: [ReadingStatement]) async throws -> (piece: ReadingPiece, longest: Duration) {
        var piece = ReadingPiece(), longest = Duration.zero
        for statement in statements {
            switch statement.answer {
            case .totals(let measures, _):
                let (rows, took) = try await self.rows(statement)
                try piece.take(rows, for: measures)
                longest = max(longest, took)
            case .values(let column, let most):
                let measure = ReadingMeasure.values(column, atMost: most)
                guard tally.wants(measure) else { continue }
                do {
                    let (rows, took) = try await self.rows(statement)
                    try piece.take(rows, listedFor: measure)
                    longest = max(longest, took)
                } catch {
                    // The tally gives up a list that is missing once.
                    if !Task.isCancelled, Self.isOfStatement(error) { continue }
                    if way != .parts, tally.pieces == 0 { take(piece) }
                    throw error
                }
            case .end, .span, .rows: break
            }
        }
        return (piece, longest)
    }

    private mutating func rows(_ statement: ReadingStatement) async throws -> (rows: [[BerryValue]], took: Duration) {
        try Task.checkCancellation()
        let left = timeLeftToRun
        guard left > .zero else { throw OutOfTime() }
        // A server takes 0 milliseconds for no limit.
        let limit = max(min(limits.statement, left), .milliseconds(100))
        let clock = self.clock, news = self.news
        let sent = clock.now(), waited = news.waited
        func passed() -> Duration { max(clock.now() - sent - (news.waited - waited), .zero) }
        do {
            let rows = try await connection.rows(statement, limit: limit, mostBytes: ReadingLimits.mostBytes) { news.waits($0) }
            let took = passed()
            busy += took
            return (rows, took)
        } catch {
            busy += passed()
            if error is SideReadTimedOut, left < limits.statement { throw OutOfTime() }
            throw error
        }
    }

    /// The time in which others were waited for does not count.
    private var timeLeftToRun: Duration { limits.run - (clock.now() - start - news.waited) }

    /// Not longer than a statement may take: the clock goes on while the Mac
    /// sleeps, and a part that spans that seems to have taken hours.
    private func rest(after took: Duration) async throws {
        guard limits.rests else { return }
        try await clock.rest(min(took, limits.statement, max(timeLeftToRun, .zero)))
    }

    /// Runs `work` again while another reading of the session has the
    /// connection. Each try waits for `Patience.forTheConnection`, and says so
    /// (`ReadingConnection.onWaitForConnection`).
    private func whenFree<Value: Sendable>(_ work: () async throws -> Value) async throws -> Value {
        // A try that finds the connection free tells nothing of the wait of the
        // one before.
        defer { news.waits(false) }
        while true {
            do { return try await work() } catch is SideConnectionInUse { continue }
        }
    }

    // MARK: Results

    private func result(_ end: ReadingResult.End?) -> ReadingResult {
        let reason: Evidence.Reason? = switch end {
        case .early(let reason): reason
        // The server can choose no page for a sample. For a whole table 0 is
        // the answer, and has no reason.
        case .finished where tally.rows == 0: .notGiven
        default: nil
        }
        return ReadingResult(
            numbers: tally.numbers(of: reading.measures, from: coverage, reason: reason, began: began, ended: ended),
            values: tally.values, rowsRead: tally.rows, share: share, timeLeft: end == nil ? timeLeft : nil,
            isOver: end != nil, mark: mark(at: end), end: end, notes: notes
        )
    }

    private func mark(at end: ReadingResult.End?) -> ReadingMark? {
        switch end {
        case .finished, .tableChanged, .notInParts: return nil
        case .rowLimit, .early, nil: break
        }
        guard !isStuck, let place, let table, let began, let ended else { return nil }
        return ReadingMark(place: place, progress: ReadingProgress(
            reading: reading, table: table, began: began, ended: ended, tally: tally, nextPart: size, largestPart: largest
        ))
    }

    private var share: Double? {
        if tally.pieces > 0, coverage == .wholeTable { return 1 }
        // The table can have more rows than the server estimates.
        return estimate.flatMap { $0 > 0 ? min(Double(tally.rows) / Double($0), 0.99) : nil }
    }

    private var timeLeft: Duration? {
        let read = tally.rows - rowsBefore
        guard way == .parts, read > 0, let estimate, estimate > tally.rows else { return nil }
        let rows = min(estimate - tally.rows, limits.mostRows.map { max($0 - read, 0) } ?? .max)
        return busy * (Double(rows) / Double(read) * (limits.rests ? 2 : 1))
    }

    // MARK: Failures

    /// Without the words of a server, which can quote a value of a row.
    private static func reason(for error: any Error, isCancelled: Bool) -> Evidence.Reason {
        if isCancelled { return .stopped }
        if error is SideReadTimedOut || error is OutOfTime { return .tookTooLong }
        // The session has closed.
        if error is CancellationError || error as? SidePlanRefused == .noConnection || error.isLostConnection { return .connectionLost }
        if error is ReadingAnswerTooLarge || error is ReadingStatements.Refusal { return .notGiven }
        guard let error = error as? DriverError else { return .serverError(code: nil) }
        if error.isStopByServer { return .stoppedByServer }
        if error.isRefusal { return .missingRight("SELECT") }
        switch error {
        // Nobody here has asked for it.
        case .cancelled: return .stoppedByServer
        case .connectionFailed: return .connectionLost
        case .queryFailed(_, let number, let fields):
            let code = fields?.code ?? number.map { String($0) }
            return code.map({ collationConflicts.contains($0) }) == true ? .cannotCompare : .serverError(code: code)
        default: return .serverError(code: nil)
        }
    }

    /// Two columns that compare text by different rules: PostgreSQL 42P21 and
    /// 42P22 (https://www.postgresql.org/docs/current/errcodes-appendix.html),
    /// MySQL 1267, 1270 and 1271
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html),
    /// SQL Server 451, 457 and 468
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors-0-to-999).
    private static let collationConflicts: Set<String> = ["42P21", "42P22", "1267", "1270", "1271", "451", "457", "468"]

    /// Whether the same statement would fail again. Not after a deadlock or a
    /// conflict with other work, such as that of a standby with the changes it
    /// takes over
    /// (https://www.postgresql.org/docs/current/hot-standby.html#HOT-STANDBY-CONFLICT).
    /// What the driver refuses by itself has no fields of the server.
    private static func isOfStatement(_ error: any Error) -> Bool {
        if error is ReadingAnswerTooLarge { return true }
        guard error is DriverError else { return false }
        return switch reason(for: error, isCancelled: false) {
        case .serverError, .cannotCompare, .missingRight:
            QueryFailure(error).fields == nil || QueryFailure(error).isAboutStatement
        default: false
        }
    }
}
