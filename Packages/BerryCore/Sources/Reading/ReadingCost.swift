import BerryDriverKit

/// What reading a table would take, told before a row is read. It has no time:
/// how fast the server reads is known only after the first part.
public struct ReadingCost: Sendable, Equatable {
    /// One way to read the table.
    public struct Offer: Sendable, Equatable {
        public let way: ReadingWay
        /// About how many rows are read, and for a sample the most. Nil when
        /// it is not known how many the table has. In parts it is the whole
        /// table, also where `ReadingLimits.mostRows` ends the reading before.
        public let rows: Int64?
        /// About how many statements one after another. Nil for the other
        /// ways, and when the number of rows is not known.
        public let parts: Int?
        /// What to say with the offer.
        public let notes: [Note]

        public init(way: ReadingWay, rows: Int64? = nil, parts: Int? = nil, notes: [Note] = []) {
            self.way = way
            self.rows = rows
            self.parts = parts
            self.notes = notes
        }
    }

    public enum Note: Sendable, Hashable {
        /// The table is a view or belongs to another server, so its query runs
        /// to the end.
        case runsView
        /// There is no key to read the table by in parts.
        case noKey
        /// The connection takes no parameters, which the parts need.
        case noParameters
        /// By the server's plan a whole table would be read again and again.
        case planReadsAll
        /// The server gave no plan, so each part may read more than its rows.
        case planNotShown
        /// The provider can charge for every row that is read.
        case costsMoney
        /// The server groups all values of a column in one statement, in its
        /// memory or on its disk.
        case groupsWholeColumn
    }

    /// Nil when it is not known, and `rowEvidence` says why.
    public let tableRows: Int64?
    /// Nil when it is not known.
    public let tableBytes: Int64?
    public let rowEvidence: Evidence
    /// By column that is read, an index that begins with it. Nil when the
    /// server did not tell the indexes.
    let leadingIndexes: [String: String]?
    /// Other tables in which rows are looked up.
    public let otherTables: [TableRef]
    /// The cheapest first. Empty when the values of a column are asked of a
    /// view, or of a table on another server, that is not known to be small.
    public let offers: [Offer]
    /// The ways that are not in `offers`, each with the reason.
    public let notOffered: [ReadingWay: Note]
    /// The cheapest way that answers the question, one of `offers`. Nil when a
    /// person has to choose: what can only be read whole can take any time.
    public let usual: ReadingWay?
    /// Whether the reading needs a confirmation of its own each time.
    public let asksFirst: Bool

    public init(
        tableRows: Int64? = nil, tableBytes: Int64? = nil, rowEvidence: Evidence, leadingIndexes: [String: String]? = nil,
        otherTables: [TableRef], offers: [Offer], notOffered: [ReadingWay: Note], usual: ReadingWay? = nil, asksFirst: Bool
    ) {
        self.tableRows = tableRows
        self.tableBytes = tableBytes
        self.rowEvidence = rowEvidence
        self.leadingIndexes = leadingIndexes
        self.otherTables = otherTables
        self.offers = offers
        self.notOffered = notOffered
        self.usual = usual
        self.asksFirst = asksFirst
    }
}

extension ReadingCost {
    init(of table: ReadableTable, for reading: TableReading, on session: Session) {
        self.init(
            of: table, for: reading, isProduction: session.isProduction, costsMoney: session.config.canChargeForRows
        )
    }

    /// `costsMoney` for a server that can charge for the rows it reads.
    init(of table: ReadableTable, for reading: TableReading, isProduction: Bool, costsMoney: Bool) {
        let always: [Note] = costsMoney ? [.costsMoney] : []
        let isSmall = table.rows.map { $0 < ReadingLimits.smallTable } ?? false
        let sample = ReadingWay.sample(rows: ReadingLimits.sampleRows)
        var offers: [Offer] = []
        var notOffered: [ReadingWay: Note] = [:]
        if table.isStored {
            let most = Int64(ReadingLimits.sampleRows)
            offers.append(Offer(way: sample, rows: table.rows.map { min($0, most) } ?? most, notes: always))
            if let key = table.keyToStart {
                let parts = table.rows.map { Self.parts(of: $0, by: key) }
                offers.append(Offer(way: .parts, rows: table.rows, parts: parts, notes: always))
            } else {
                notOffered[.parts] = table.key == nil || table.takesParameters ? .noKey : .noParameters
            }
        } else {
            notOffered = [sample: .runsView, .parts: .runsView]
        }
        // `ReadingStatements.whole(of:)` lists no values of a larger table.
        if isSmall || !reading.measures.contains(where: \.groupsValues) {
            offers.append(Offer(way: .whole, rows: table.rows, notes: table.isStored ? always : always + [.runsView]))
        } else {
            notOffered[.whole] = .groupsWholeColumn
        }

        let countsOnly = reading.measures.allSatisfy { $0 == .rows }
        let usual: ReadingWay? = if !table.isStored {
            nil
        } else if isProduction {
            sample
        } else if isSmall {
            .whole
        } else if countsOnly {
            // A sample does not tell how many rows there are. In parts, libSQL
            // passes over the rows of each one twice: once to find its end.
            // One statement passes over them once, and somebody can pay for
            // each.
            table.keyToStart == nil || costsMoney ? .whole : .parts
        } else {
            sample
        }
        var others: [TableRef] = []
        for case .withoutParent(let parent) in reading.measures where !others.contains(parent.parent) {
            others.append(parent.parent)
        }
        self.init(
            tableRows: table.rows, tableBytes: table.bytes, rowEvidence: table.evidence,
            leadingIndexes: table.leadingIndexes, otherTables: others, offers: offers, notOffered: notOffered, usual: usual,
            asksFirst: isProduction || costsMoney
        )
    }

    /// The first parts are of this size, and later ones follow the time that
    /// they take.
    private static func parts(of rows: Int64, by key: ReadingKey) -> Int {
        if case .pages(let pages) = key { return pages.count(ofParts: ReadingLimits.firstPart) }
        return Int((max(rows, 1) - 1) / Int64(ReadingLimits.firstPart)) + 1
    }

    /// The cost once the plan of a part is known. Reading in parts is offered
    /// no longer when each part would read a whole table, and only the sample
    /// is left when that is a parent. For `.readsParent` a smaller part may
    /// still have a better plan, so that is asked first.
    func checked(by plan: PartPlan) -> ReadingCost {
        switch plan {
        case .seeks: self
        case .notShown: with(offers.map { $0.way == .parts ? $0.adding(.planNotShown) : $0 }, notOffered)
        case .readsTable: without([.parts], because: .planReadsAll)
        case .readsParent: without([.parts, .whole], because: .planReadsAll)
        }
    }

    /// Of a way that was not offered before, the first reason stays.
    func without(_ ways: [ReadingWay], because reason: Note) -> ReadingCost {
        let reasons = notOffered.merging(ways.map { ($0, reason) }, uniquingKeysWith: { first, _ in first })
        return with(offers.filter { !ways.contains($0.way) }, reasons)
    }

    private func with(_ offers: [Offer], _ notOffered: [ReadingWay: Note]) -> ReadingCost {
        // Parts are the usual way of a count alone, and there only the whole
        // table answers it as well. That is the last offer.
        let usual = self.usual.flatMap { way -> ReadingWay? in
            offers.contains { $0.way == way } ? way : offers.last?.way
        }
        return ReadingCost(
            tableRows: tableRows, tableBytes: tableBytes, rowEvidence: rowEvidence, leadingIndexes: leadingIndexes,
            otherTables: otherTables, offers: offers, notOffered: notOffered, usual: usual, asksFirst: asksFirst
        )
    }
}

extension ReadingCost.Offer {
    fileprivate func adding(_ note: ReadingCost.Note) -> Self {
        Self(way: way, rows: rows, parts: parts, notes: notes.contains(note) ? notes : notes + [note])
    }
}

extension ReadingMeasure {
    /// The columns of the table that are read for it.
    var columns: [String] {
        switch self {
        case .rows: []
        case .filled(let column), .longest(let column), .values(let column, _): [column]
        case .withoutParent(let parent): parent.columns
        }
    }

    fileprivate var groupsValues: Bool {
        if case .values = self { true } else { false }
    }
}

extension TableReading {
    /// What this reading would take. Reads the catalog alone, and of a SQLite
    /// table the smallest and the largest number of a row, one entry each.
    ///
    /// Throws `SidePlanRefused.noConnection` when no other connection sees
    /// the database of the session, since the reading could not run either.
    ///
    /// Leaves a connection open for the reading that may follow, also when it
    /// throws. Without one, call `Session.closeReadingConnection()`.
    public func cost(on session: Session) async throws -> ReadingCost {
        let session = session.requiring(database: table.catalog)
        return try await cost(on: session, by: ReadingConnection(session: session))
    }

    /// Leaves `connection` open for the reading that may follow.
    func cost(on session: Session, by connection: ReadingConnection) async throws -> ReadingCost {
        ReadingCost(of: try await ReadableTable.read(for: self, of: session, on: connection), for: self, on: session)
    }
}

extension ConnectionConfig {
    /// A libSQL server that is not on this Mac can be one of a provider that
    /// charges by the rows it reads
    /// (https://docs.turso.tech/help/usage-and-billing).
    fileprivate var canChargeForRows: Bool {
        guard driver == .libsql else { return false }
        let endpoint = Self.parseLibSQLEndpoint(host: host, port: port, tlsMode: tlsMode)
        return endpoint.map { !Self.isThisMac($0.host) } ?? true
    }
}
