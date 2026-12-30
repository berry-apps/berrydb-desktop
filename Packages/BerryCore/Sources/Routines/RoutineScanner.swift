import BerryDriverKit

/// Finds in the text of a routine which tables it reads and writes, which
/// routines it calls, and whether it runs statements that the text does not
/// show.
///
/// It follows words and names and builds no syntax tree, so what it finds is a
/// suggestion. What it cannot tell stays visible: a name that is no known
/// table is given as `notFound`, a known table in a place that is not
/// understood as `named`, and a text that is not read to its end has a gap.
public struct RoutineScanner: Sendable {
    /// Rises when the same text can give another result, so that stored
    /// results are made again.
    public static let version = 1

    let driver: DriverID
    let names: TableNames
    let routines: RoutineNames
    let home: String?

    /// - Parameters:
    ///   - names: tables and views, and the routines by their names.
    ///   - home: the schema that a name without one means, where the engine has
    ///     a rule for it. On MySQL and MariaDB the database of the routine
    ///     counts before it, on SQL Server the schema of the routine.
    public init(driver: DriverID, names: TableNames, routines: RoutineNames, home: String?) {
        self.driver = driver
        self.names = names
        self.routines = routines
        self.home = home
    }

    /// `text` is masked already. Never throws: what it does not understand is a
    /// gap.
    public func scan(_ text: String, of routine: RoutineID, facts: RoutineFacts, form: RoutineText.Form) -> RoutineUses {
        findings(in: text, of: routine, facts: facts, form: form).result
    }

    /// With the count of steps, which the tests hold to the length of the text.
    func findings(in text: String, of routine: RoutineID, facts: RoutineFacts, form: RoutineText.Form) -> RoutineFindings {
        let findings = RoutineFindings(self, routine: routine, facts: facts)
        if let language = facts.language, !Self.isSQL(language) {
            findings.add(gap: .otherLanguage(language))
            return findings
        }
        // The catalog of SQLite holds the whole statement of a trigger.
        if driver == .sqlite || driver == .libsql, routine.kind == .trigger {
            let tokens = CatalogToken.all(in: text).filter { $0.kind != .comment }
            for table in SQLiteRules.TriggerWrites(tokens, on: routine.table?.name ?? "").tables where !table.isEmpty {
                findings.add(findings.place(of: [table], isRunTime: false), .writes)
            }
            findings.knowsWrites = true
        }
        var pass = RoutineTextPass(text, findings: findings, isProcedural: Self.isProcedural(facts.language))
        pass.run(hasHead: form == .statement)
        return findings
    }

    static func isSQL(_ language: String) -> Bool {
        ["SQL", "PLPGSQL", "T-SQL", "TSQL", "TRANSACT-SQL"].contains(language.uppercased())
    }

    /// Whether `SELECT … INTO x` fills a variable. Nil when it is not known.
    static func isProcedural(_ language: String?) -> Bool? { language.map { $0.uppercased() == "PLPGSQL" } }
}

/// The routines of a connection by the names that a call can have.
public struct RoutineNames: Sendable {
    private let routines: [String: [RoutineID]]
    let schemas: Set<String>

    /// Triggers are left out, since nothing calls one.
    public init(_ routines: [RoutineID]) {
        var byName: [String: [RoutineID]] = [:]
        for routine in routines where routine.kind != .trigger {
            byName[routine.name.lowercased(), default: []].append(routine)
            // `close_month(p_day date)` of PostgreSQL is called without its
            // arguments.
            if routine.name.hasSuffix(")"), let open = routine.name.firstIndex(of: "("), open > routine.name.startIndex {
                byName[routine.name[..<open].lowercased(), default: []].append(routine)
            }
        }
        self.routines = byName
        schemas = Set(routines.compactMap { $0.database?.lowercased() })
    }

    /// Every routine that the name can mean.
    /// - Parameter path: the parts of the name, at most a schema and the name.
    func candidates(_ path: [String]) -> [RoutineID] {
        let found = routines[path.last?.lowercased() ?? ""] ?? []
        guard path.count > 1 else { return found }
        return found.filter { $0.database?.lowercased() == path[path.count - 2].lowercased() }
    }
}

/// What the passes over one routine found.
final class RoutineFindings {
    let scanner: RoutineScanner
    let settings: RoutineTokens.Settings
    /// Whether `inserted` and `deleted` of SQL Server are the changed rows.
    let isTrigger: Bool
    /// The schemas that a name without one is looked up in, in their order.
    /// Nil when the caller decides.
    private let homes: [String]?
    /// The first of them.
    var home: String? { homes?.first }
    /// Whether the writes come from another reading of the same text.
    var knowsWrites = false
    /// The temporary tables that stand for a name now, and those that ever did.
    private(set) var temporaries: Set<String> = []
    private(set) var everTemporary: Set<String> = []
    var steps = 0

    private struct Place {
        let target: RoutineUse.Target
        /// The name, when the caller decides which table it means.
        var undecided: String?
        /// It belongs to the server, so it is no table that is missing.
        var isServers = false
    }

    private struct Entry: Hashable {
        let place: Int
        let action: RoutineUse.Action
    }

    private var places: [Place] = []
    private var known: [String: Int] = [:]
    /// Those that lead to no known table, by their names in lower case.
    private var others: [String: Int] = [:]
    private var entries: [Entry] = []
    private var isEntered: Set<Entry> = []
    private var mentions: [Int] = []
    private var isMentioned: Set<Int> = []
    private var calls: [RoutineUse] = []
    private var isCalled: Set<String> = []
    private var gaps: [RoutineGap] = []
    private var isGap: Set<RoutineGap> = []
    /// Texts in quotes that nothing in the routine runs directly.
    private var texts: [(text: String, depth: Int)] = []

    init(_ scanner: RoutineScanner, routine: RoutineID, facts: RoutineFacts) {
        self.scanner = scanner
        settings = RoutineTokens.Settings(facts.settings, driver: scanner.driver)
        isTrigger = routine.kind == .trigger
        homes = switch scanner.driver {
        // The server changes to the database of the routine
        // (https://dev.mysql.com/doc/refman/8.4/en/stored-routines-syntax.html,
        // https://mariadb.com/docs/server/server-usage/stored-routines/stored-procedures/create-procedure).
        case .mysql: (routine.database ?? scanner.home).map { [$0] }
        // First the schema of the routine, then dbo. The documentation tells
        // only the second step
        // (https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/ownership-and-user-schema-separation).
        case .sqlserver: [routine.database, scanner.home ?? "dbo"].compactMap { $0 }
        case .postgres: Self.searchPath(in: facts.settings) ?? scanner.home.map { [$0] }
        default: scanner.home.map { [$0] }
        }
    }

    /// The schemas of `search_path=app, public`. Nil without the setting, and
    /// when it names the schema of whoever runs the routine.
    private static func searchPath(in settings: [String]) -> [String]? {
        guard let setting = settings.last(where: { $0.lowercased().hasPrefix("search_path=") }) else { return nil }
        let value = String(setting.dropFirst("search_path=".count))
        let tokens = RoutineTokens(value, driver: .postgres, settings: .init([], driver: .postgres))
        var schemas: [String] = []
        for index in tokens.items.indices where !tokens.isSign(",", at: index) {
            guard tokens.isName(index) || tokens.isString(index) else { return nil }
            let schema = tokens.value(index)
            if schema == "$user" { return nil }
            schemas.append(tokens.items[index].kind == .word ? schema.foldedByPostgres : schema)
        }
        return schemas
    }

    // MARK: Names

    /// What the name stands for, as a number that `add` and `mention` take.
    /// - Parameter isRunTime: whether it stands in a statement that the
    ///   routine runs as a text.
    func place(of path: [String], isRunTime: Bool) -> Int {
        // On SQL Server such a statement is a batch of its own, whose names
        // are looked up in the default schema of the user, then in dbo
        // (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-executesql-transact-sql,
        // https://learn.microsoft.com/en-us/sql/relational-databases/security/authentication-access/ownership-and-user-schema-separation).
        let homes = isRunTime && scanner.driver == .sqlserver ? nil : self.homes
        let key = (homes == nil ? "?" : "") + path.joined(separator: TableRef.separator)
        if let place = known[key] { return place }
        steps += 1
        let found = Self.look(for: path, homes: homes, scanner)
        let place = other(found.target).map { others[$0] ?? places.count } ?? places.count
        if place == places.count { places.append(found) }
        if let key = other(found.target) { others[key] = place }
        known[key] = place
        return place
    }

    /// The same for `#Work` and `#work`, which SQL Server and SQLite take for
    /// one table. Nil for a known table, whose spelling is that of the list, and
    /// where the case can count.
    private func other(_ target: RoutineUse.Target) -> String? {
        guard [.sqlserver, .sqlite, .libsql].contains(scanner.driver) else { return nil }
        return switch target {
        case .temporary(let name): "temporary" + TableRef.separator + name.lowercased()
        case .notFound(let name): "missing" + TableRef.separator + name.lowercased()
        case .elsewhere(let name): "elsewhere" + TableRef.separator + name.lowercased()
        default: nil
        }
    }

    /// Whether two names lead to one table.
    func isSame(_ one: Int, _ other: Int) -> Bool { one == other || places[one].target == places[other].target }

    private static func look(for path: [String], homes: [String]?, _ scanner: RoutineScanner) -> Place {
        let written = path.joined(separator: ".")
        let name = path.last ?? ""
        let isTemporary = switch scanner.driver {
        case .sqlserver: name.hasPrefix("#")
        case .postgres: path.count == 2 && path[0] == "pg_temp"
        case .sqlite, .libsql: path.count == 2 && path[0].lowercased() == "temp"
        default: false
        }
        if isTemporary { return Place(target: .temporary(name)) }
        let server = ServerNames(driver: scanner.driver)
        let isServers = server.isTable(path.map(server.spelled))
        guard let local = local(path, scanner) else { return Place(target: .elsewhere(written), isServers: isServers) }
        var found = scanner.names.candidates(local).map { TableRef(database: $0.database, name: $0.name) }
        if local.count == 1 { found = first(of: found, in: homes, schema: \.database) }
        if found.count == 1 { return Place(target: .object(found[0])) }
        if found.count > 1 { return Place(target: .oneOf(found), undecided: local.count == 1 && homes == nil ? name : nil) }
        if isServers { return Place(target: .notFound(written), isServers: true) }
        // A database that is not in the list, where one server or file has
        // several of them.
        if local.count == 2, [.mysql, .sqlite, .libsql].contains(scanner.driver) {
            let schema = local[0].lowercased()
            let isHere = scanner.names.schemas.contains(schema) || homes?.contains { $0.lowercased() == schema } == true
            let isMain = scanner.driver != .mysql && schema == "main"
            if !isHere, !isMain { return Place(target: .elsewhere(written)) }
        }
        return Place(target: .notFound(written))
    }

    /// The name without its database when that is the one of the connection.
    /// Nil for one of another database or server, and when it is not known
    /// which database this is.
    private static func local(_ path: [String], _ scanner: RoutineScanner) -> [String]? {
        var path = path
        if path.count > 2 {
            let isHere = path[0].isEmpty || path[0].lowercased() == scanner.names.database?.lowercased()
            guard path.count == 3, isHere else { return nil }
            path.removeFirst()
        }
        // `shop..orders` leaves the schema out.
        if path.count == 2, path[0].isEmpty { path.removeFirst() }
        return path
    }

    private static func first<Found>(of found: [Found], in homes: [String]?, schema: (Found) -> String?) -> [Found] {
        guard let homes else { return found }
        for home in homes {
            let here = found.filter { one in schema(one).map { $0.lowercased() == home.lowercased() } ?? true }
            if !here.isEmpty { return here }
        }
        return []
    }

    // MARK: Temporary tables

    func makeTemporary(_ key: String) {
        temporaries.insert(key)
        everTemporary.insert(key)
    }

    func dropTemporary(_ key: String) -> Bool { temporaries.remove(key) != nil }

    func place(ofTemporary name: String) -> Int {
        let key = "temporary" + TableRef.separator + TableRef.separator + (scanner.driver == .postgres ? name : name.lowercased())
        if let place = known[key] { return place }
        places.append(Place(target: .temporary(name)))
        known[key] = places.count - 1
        return places.count - 1
    }

    // MARK: Adding

    func add(_ place: Int, _ action: RoutineUse.Action) {
        if action == .writes && knowsWrites || places[place].isServers { return }
        let entry = Entry(place: place, action: action)
        guard isEntered.insert(entry).inserted else { return }
        entries.append(entry)
        if let name = places[place].undecided { add(gap: .dependsOnCaller(name)) }
    }

    /// Notes a name at a place that is not understood.
    func mention(_ place: Int) {
        if isMentioned.insert(place).inserted { mentions.append(place) }
    }

    func isKnown(_ place: Int) -> Bool {
        switch places[place].target {
        case .object, .oneOf: true
        default: false
        }
    }

    func add(gap: RoutineGap) {
        if isGap.insert(gap).inserted { gaps.append(gap) }
    }

    func add(text: String, depth: Int) { texts.append((text, depth)) }

    /// Whether the name is of this database, as far as it says.
    func isHere(_ path: [String]) -> Bool { Self.local(path, scanner) != nil }

    /// Whether the list of routines has the name.
    func isListed(_ path: [String]) -> Bool { Self.local(path, scanner).map { !scanner.routines.candidates($0).isEmpty } ?? false }

    /// - Parameters:
    ///   - isCertain: CALL or EXEC stands before the name. Otherwise it can be
    ///     a function of the server, which no list has.
    func call(_ path: [String], isCertain: Bool, isRunTime: Bool) {
        let key = (isCertain ? "!" : "") + (isRunTime ? "?" : "") + path.joined(separator: TableRef.separator)
        guard isCalled.insert(key).inserted else { return }
        steps += 1
        let driver = scanner.driver
        let written = path.joined(separator: ".")
        let server = ServerNames(driver: driver)
        let isServers = path.count > 1 && server.isSchema(server.spelled(path[path.count - 2]))
        guard let local = Self.local(path, scanner) else {
            if isServers { return }
            // `t.c.value(…)` of SQL Server is a method of a column.
            if isCertain || driver == .postgres { calls.append(RoutineUse(target: .elsewhere(written), action: .calls, basis: .text)) }
            return
        }
        let homes = isRunTime && driver == .sqlserver ? nil : self.homes
        var found = scanner.routines.candidates(local)
        if local.count == 1 { found = Self.first(of: found, in: homes, schema: \.database) }
        // CALL runs a procedure, an expression a function. The two can have
        // the same name on MySQL.
        let fitting = found.filter { ($0.kind == .procedure) == isCertain }
        if !fitting.isEmpty { found = fitting }
        if found.isEmpty {
            let schema = local.count == 2 ? local[0].lowercased() : ""
            let isSchema = scanner.routines.schemas.contains(schema) || scanner.names.schemas.contains(schema)
            // The prefix `sp_` is reserved for the procedures of the server
            // (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-procedure-transact-sql).
            let isSystemProcedure = driver == .sqlserver && local.count == 1 && local[0].lowercased().hasPrefix("sp_") && !isListed(path)
            if isServers || isSystemProcedure { return }
            guard isCertain || local.count == 2 && (isSchema || driver == .mysql || driver == .postgres) else { return }
            let isElsewhere = driver == .mysql && local.count == 2 && !isSchema
            calls.append(RoutineUse(target: isElsewhere ? .elsewhere(written) : .notFound(written), action: .calls, basis: .text))
            return
        }
        // Without a schema a function of the server can be meant as well, unless
        // the one that is found is where everybody looks.
        let isUsual = found.allSatisfy { $0.database == nil || $0.database == scanner.names.defaultSchema }
        let isTold = isCertain || local.count > 1 || homes != nil || isUsual
        // Overloads differ in their arguments, which are not compared, so each
        // is only named.
        calls += found.map { RoutineUse(target: .routine($0), action: found.count == 1 && isTold ? .calls : .named, basis: .text) }
        if Set(found.map(\.database)).count > 1 { add(gap: .dependsOnCaller(written)) }
    }

    // MARK: Result

    var result: RoutineUses {
        // A routine that shows every statement compares and stores the texts it
        // has. In one that runs a text, or whose quotes do not close, any of
        // them can be a part of a statement.
        if isGap.contains(.runTimeStatement) || isGap.contains(.notGiven) {
            // Reading one can add those in its own quotes.
            var next = 0
            while next < texts.count {
                mention(in: texts[next].text, depth: texts[next].depth)
                next += 1
            }
            texts = []
        }
        var uses: [RoutineUse] = []
        var isAdded: Set<RoutineUse> = []
        func add(_ use: RoutineUse) {
            if isAdded.insert(use).inserted { uses.append(use) }
        }
        var tables: Set<TableRef> = []
        for entry in entries {
            add(RoutineUse(target: places[entry.place].target, action: entry.action, basis: .text))
            tables.formUnion(Self.tables(of: places[entry.place].target))
        }
        calls.forEach(add)
        for place in mentions where tables.isDisjoint(with: Self.tables(of: places[place].target)) {
            add(RoutineUse(target: places[place].target, action: .named, basis: .text))
        }
        return RoutineUses(uses: uses, gaps: gaps)
    }

    private static func tables(of target: RoutineUse.Target) -> [TableRef] {
        switch target {
        case .object(let table): [table]
        case .oneOf(let tables): tables
        default: []
        }
    }

    /// The known tables whose names stand in a text, which can be a part of a
    /// statement or a name alone.
    private func mention(in text: String, depth: Int) {
        guard !text.isEmpty else { return }
        // Most texts are a value of one word, which needs no lexer.
        if text.utf8.allSatisfy(Self.isPartOfWord) {
            steps += 1
            mention(written: [text], isQuoted: false)
            return
        }
        RoutineTextPass(text, findings: self, isProcedural: nil, isRunTime: true, depth: depth).mentionNames()
    }

    private static func isPartOfWord(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "_"), 0x80...: true
        default: false
        }
    }

    /// In a text a name can be handed to `quote_ident`, and then its case
    /// counts, or be a part of a statement, where PostgreSQL folds it.
    func mention(written path: [String], isQuoted: Bool) {
        var place = self.place(of: path, isRunTime: true)
        if !isKnown(place), !isQuoted, scanner.driver == .postgres {
            place = self.place(of: path.map(\.foldedByPostgres), isRunTime: true)
        }
        if isKnown(place) { mention(place) }
    }
}

/// One reading of a text from left to right.
struct RoutineTextPass {
    /// A name with its parts as the engine takes them.
    private struct Name {
        /// At most five, which is one more than any engine knows.
        let path: [String]
        /// The items it stands in.
        let range: Range<Int>

        var last: String { path[path.count - 1] }
    }

    private enum Kind { case select, insert, update, delete, merge, other }

    /// What stands in a FROM.
    private enum Source {
        case table(Int)
        /// One of `results`.
        case result(Int)
        /// A variable, the changed rows of a trigger, or what a function gives.
        case other
    }

    /// The rows of a query or of a join in parentheses. A result keeps the
    /// numbers of those it is made of and no copy of their tables, whose number
    /// can grow with each level.
    private struct Result {
        /// Which table a write through the result can go to.
        enum Origin {
            case unknown, one(Int), several
        }

        var sources: [Source] = []
        var origin = Origin.unknown
        /// Without a query, so the tables in it are those of the statement.
        var isGroup = false
        /// Its own query is being read.
        var isOpen = false
    }

    /// What is open between two parentheses, or the statement outside of all.
    private struct Frame {
        var kind: Kind?
        var isInFrom = false
        var expectsSource = false
        /// CASE expressions that are open.
        var cases = 0
        /// What its own FROM reads, without that of a query inside a condition.
        var sources: [Source] = []
        var aliases: [String: Source] = [:]
        /// Of UPDATE and DELETE where the name can be an alias that only a
        /// later FROM explains.
        var targets: [Name] = []
        /// An alias behind the closing parenthesis names a result.
        var isSource = false
        /// The parentheses hold a join and no query.
        var isGroup = false
        /// They hold the arguments of a function.
        var isCall = false
        /// The common table expression that the parentheses define, and the
        /// number of its result where it can read itself.
        var defines: (name: String, result: Int?)?
        /// The names that a WITH of this frame gave.
        var commonTables: [String] = []
        /// Whether a common table expression can read itself.
        var isRecursive = false
        /// The statement behind the list of a WITH follows.
        var isAfterCommonTables = false
        /// `UPDATE a JOIN b SET a.x = 1` of MySQL: which of the tables is
        /// written shows behind SET.
        var isJoinedUpdate = false
        var hasSet = false
        var isAssigning = false
        var expectsAssignment = false
        /// A column was assigned without the name of its table.
        var hasPlainAssignment = false
    }

    private var tokens: RoutineTokens
    private let findings: RoutineFindings
    /// Whether the text is in PL/pgSQL. Nil when that is not known.
    private var isProcedural: Bool?
    /// Whether the routine runs the text, or a part of it, as a statement.
    private let isRunTime: Bool
    private let depth: Int
    private let driver: DriverID

    private var position = 0
    private var frames = [Frame()]
    /// Those of the statement.
    private var results: [Result] = []
    private var commonTables: [String: [Int]] = [:]
    /// The `(` that opens the common table expression named last.
    private var opening: (name: String, result: Int?, place: Int)?
    /// The `(` of the function that stands in a FROM.
    private var sourceCall: Int?
    /// The results whose tables were added as used.
    private var usedResults: Set<Int> = []
    /// BEGIN and CASE without their END.
    private var openBlocks = 0
    /// Where the pass saw a temporary table made.
    private var madeTemporary: [String: Int] = [:]
    private var isTriggerHead = false
    /// The texts before it are placed with the statement they belong to.
    private var endOfPlacedTexts = 0
    private var aliasNames: Set<String> = []
    /// Those of the routine by their names. Where a table is expected such a
    /// name still means the table.
    private var parameters: Set<String> = []

    init(_ text: String, findings: RoutineFindings, isProcedural: Bool?, isRunTime: Bool = false, depth: Int = 0) {
        tokens = RoutineTokens(text, driver: findings.scanner.driver, settings: findings.settings)
        self.findings = findings
        self.isProcedural = isProcedural
        self.isRunTime = isRunTime
        self.depth = depth
        driver = findings.scanner.driver
        findings.steps += tokens.reads + tokens.items.count
    }

    private var count: Int { tokens.items.count }
    private var top: Int { frames.count - 1 }

    // MARK: The whole text

    mutating func run(hasHead: Bool) {
        if hasHead, !readHead() { return }
        while position < count {
            findings.steps += 1
            readNext()
        }
        finishStatement()
        // The text ends in the middle of a statement or a block.
        if tokens.isCut || openBlocks > 0 { findings.add(gap: .notGiven) }
        mentionNames()
    }

    /// Notes the names that `run` did not place. In a text that is not run as
    /// a whole these are all of them.
    func mentionNames() {
        let names = findings.scanner.names
        for index in tokens.items.indices where !tokens.items[index].isPlaced {
            findings.steps += 1
            if tokens.isString(index) {
                if depth < PostgresRoutineText.mostNested { findings.add(text: tokens.value(index), depth: depth + 1) }
                continue
            }
            guard tokens.isName(index), !tokens.isVariable(index) else { continue }
            let name = part(index)
            if tokens.isSign(".", at: index - 1), !tokens.isSign(".", at: index - 2) {
                if tokens.isName(index - 2), !tokens.isSign("%", at: index - 3) {
                    let schema = part(index - 2)
                    if names.schemas.contains(schema.lowercased()) || schema.lowercased() == "main" { mention([schema, name], at: index) }
                    continue
                }
                // The schema of `%I.orders` is put in later.
                guard isRunTime else { continue }
            }
            if tokens.isSign(".", at: index + 1) {
                if aliasNames.contains(key(name)) || ["NEW", "OLD"].contains(tokens.word(index)) { continue }
                // It is the schema of a function, also where a table has its
                // name.
                if tokens.isName(index + 2), tokens.isSign("(", at: index + 3) { continue }
                // It is the schema of the next name.
                if names.schemas.contains(name.lowercased()), tokens.isName(index + 2),
                   findings.isKnown(findings.place(of: [name, part(index + 2)], isRunTime: isRunTime)) { continue }
            }
            if let word = tokens.word(index), RoutineWords.neverNames.contains(word) { continue }
            if isChangedRows([name]) { continue }
            if parameters.contains(key(name)), tokens.word(index - 1) != "TABLE" { continue }
            // It can be of a temporary table that another part of the routine
            // made.
            let temporary = temporaryKey([name])
            if findings.everTemporary.contains(temporary), index >= madeTemporary[temporary] ?? 0 { continue }
            mention([name], at: index)
        }
    }

    private func mention(_ path: [String], at index: Int) {
        if isRunTime {
            findings.mention(written: path, isQuoted: tokens.items[index].kind == .quotedName)
        } else {
            let place = findings.place(of: path, isRunTime: false)
            if findings.isKnown(place) { findings.mention(place) }
        }
    }

    // MARK: The head

    /// Reads `CREATE PROCEDURE name (…)` or `CREATE TRIGGER name … ON table`,
    /// whose names are no use. The name can differ from that of the routine:
    /// `sp_rename` of SQL Server does not change the text
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-rename-transact-sql).
    /// False when the text is in another language.
    private mutating func readHead() -> Bool {
        guard let kindPlace = headKind() else { return true }
        position = kindPlace + 1
        while ["IF", "NOT", "EXISTS"].contains(tokens.word(position)) { position += 1 }
        guard let name = name(at: position) else { return true }
        setPlaced(name.range)
        position = name.range.upperBound
        if tokens.word(kindPlace) == "TRIGGER" {
            readTriggerHead()
        } else if driver == .sqlserver {
            skipToBody()
        } else {
            readParameters()
            guard driver == .postgres else { return true }
            let text = tokens.routineText(from: 0)
            if let language = text.language {
                guard RoutineScanner.isSQL(language) else {
                    findings.add(gap: .otherLanguage(language))
                    return false
                }
                isProcedural = isProcedural ?? RoutineScanner.isProcedural(language)
            }
            switch text.body {
            case .text(let place)?:
                readBody(at: place, isProcedural: isProcedural)
                position = place + 1
            case .statements?: break
            // What the function does is not in the text.
            case nil: findings.add(gap: .notGiven)
            }
        }
        return true
    }

    /// Reads `(IN p_id int, …)`. The types stay for `mentionNames`, since one
    /// can be the rows of a table.
    private mutating func readParameters() {
        guard let close = closing(at: position) else { return }
        findings.steps += close - position
        var place = position + 1
        while place < close {
            while ["IN", "OUT", "INOUT", "VARIADIC"].contains(tokens.word(place)) { place += 1 }
            // `f(orders)` and `f(orders DEFAULT NULL)` have a type alone.
            if tokens.isName(place), tokens.isName(place + 1), tokens.word(place + 1) != "DEFAULT" { parameters.insert(key(part(place))) }
            while place < close, !tokens.isSign(",", at: place) { place = closing(at: place).map { $0 + 1 } ?? place + 1 }
            place += 1
        }
        position = close + 1
    }

    /// The place of the word that says what is created. Nil when that is no
    /// routine. An account and some options can stand before it.
    private func headKind() -> Int? {
        guard ["CREATE", "ALTER"].contains(tokens.word(0)) else { return nil }
        let others: Set<String> = ["VIEW", "TABLE", "INDEX", "PACKAGE", "AS"]
        let place = tokens.items.indices.prefix(24).first {
            RoutineWords.routineKinds.contains(tokens.items[$0].word) || others.contains(tokens.items[$0].word)
        }
        return place.flatMap { RoutineWords.routineKinds.contains(tokens.items[$0].word) ? $0 : nil }
    }

    private mutating func readTriggerHead() {
        let start = position
        while position < count, tokens.word(position) != "ON" { position += 1 }
        guard position < count else {
            position = start
            return
        }
        // The columns of UPDATE OF are those of the table of the trigger, which
        // the list of the server tells.
        setPlaced(start..<position)
        position += 1
        if let table = name(at: position) {
            setPlaced(table.range)
            position = table.range.upperBound
        }
        if driver == .sqlserver { skipToBody() }
        if driver == .postgres {
            isTriggerHead = true
            // The other table of a constraint trigger.
            if tokens.word(position) == "FROM", let other = name(at: position + 1) { position = other.range.upperBound }
        }
    }

    /// The parameters and options of SQL Server end at AS, which a function can
    /// leave out
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/create-function-transact-sql).
    private mutating func skipToBody() {
        let start = position
        while position < count {
            switch tokens.word(position) {
            case "AS" where !["EXEC", "EXECUTE"].contains(tokens.word(position - 1)) && !tokens.isVariable(position - 1):
                position += 1
                return
            case "BEGIN", "RETURN": return
            default: position = closing(at: position).map { $0 + 1 } ?? position + 1
            }
        }
        // No body is recognised, so everything is read.
        position = start
    }

    // MARK: Names

    private func part(_ index: Int) -> String {
        let value = tokens.value(index)
        return driver == .postgres && tokens.items[index].kind == .word ? value.foldedByPostgres : value
    }

    /// The whole name at `index`, however long it is, so that no part of it is
    /// read twice.
    private func name(at index: Int, takesTexts: Bool = false) -> Name? {
        guard tokens.isName(index) || takesTexts && tokens.isString(index) else { return nil }
        var path = [part(index)]
        var end = index + 1
        while tokens.isSign(".", at: end) {
            if tokens.isName(end + 1) {
                if path.count < 5 { path.append(part(end + 1)) }
                end += 2
            } else if driver == .sqlserver, tokens.isSign(".", at: end + 1) {
                if path.count < 5 { path.append("") }
                end += 1
            } else {
                break
            }
        }
        findings.steps += end - index
        return Name(path: path, range: index..<end)
    }

    private mutating func setPlaced(_ range: Range<Int>) {
        findings.steps += range.count
        for index in range { tokens.items[index].isPlaced = true }
    }

    /// The same for two spellings of one alias.
    private func key(_ name: String) -> String { driver == .postgres ? name : name.lowercased() }

    /// Empty for a name that is of no temporary table. MySQL keeps one in a
    /// database, so its name can stand behind that of the database
    /// (https://dev.mysql.com/doc/refman/8.4/en/create-temporary-table.html).
    private func temporaryKey(_ path: [String]) -> String {
        guard path.count < 3 else { return "" }
        let schema = path.count == 2 ? path[0] : ""
        let isOwn = schema.isEmpty || driver == .mysql && schema.lowercased() == findings.home?.lowercased()
        return isOwn || driver == .postgres && schema == "pg_temp" ? key(path[path.count - 1]) : ""
    }

    /// `inserted` and `deleted` in a trigger of SQL Server
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/triggers/use-the-inserted-and-deleted-tables).
    private func isChangedRows(_ path: [String]) -> Bool {
        driver == .sqlserver && findings.isTrigger && path.count == 1 && ["inserted", "deleted"].contains(path[0].lowercased())
    }

    private mutating func place(of name: Name) -> Int {
        guard findings.temporaries.contains(temporaryKey(name.path)) else { return findings.place(of: name.path, isRunTime: isRunTime) }
        setPlaced(name.range)
        return findings.place(ofTemporary: name.last)
    }

    private func closing(at index: Int) -> Int? { tokens.closings[index] }

    private func startsQuery(_ index: Int) -> Bool { ["SELECT", "WITH", "VALUES", "TABLE"].contains(tokens.word(index)) }

    // MARK: One token

    private mutating func readNext() {
        switch tokens.items[position].kind {
        case .sign("("): open()
        case .sign(")"): close()
        case .sign(";"):
            finishStatement()
            position += 1
        case .sign(","):
            if frames[top].isInFrom { frames[top].expectsSource = true }
            if frames[top].isAssigning { frames[top].expectsAssignment = true }
            position += 1
        case .word:
            readWord()
        case .quotedName:
            readName()
        case .string where frames[top].expectsSource && driver != .postgres:
            readSource()
        default:
            frames[top].expectsSource = false
            position += 1
        }
    }

    private mutating func readName() {
        if frames[top].expectsSource { readSource() } else { readPath() }
    }

    private mutating func open() {
        var frame = Frame()
        if let opening, opening.place == position {
            frame.defines = (opening.name, opening.result)
            self.opening = nil
        } else if sourceCall == position {
            frame.isSource = true
            frame.isCall = true
        } else if frames[top].expectsSource {
            frames[top].expectsSource = false
            frame.isSource = true
            // Without a query inside, the parentheses group a join.
            if !startsQuery(position + 1) {
                frame.isGroup = true
                frame.kind = .select
                frame.isInFrom = true
                frame.expectsSource = true
            }
        }
        frames.append(frame)
        position += 1
    }

    private mutating func close() {
        position += 1
        guard var closed = frames.popLast() else { return }
        guard !frames.isEmpty else {
            // It closes nothing.
            frames.append(closed)
            return
        }
        settle(closed)
        if closed.isCall { closed.sources = [.other] }
        if let (name, open) = closed.defines {
            let result = add(closed)
            if let open {
                results[open] = results[result]
            } else {
                define(name, as: result)
            }
            frames[top].isAfterCommonTables = true
            if tokens.isSign(",", at: position) { readCommonTable(at: position + 1) }
        } else if closed.isSource {
            let result = add(closed)
            frames[top].sources.append(.result(result))
            if closed.isGroup { handOver(closed.aliases) }
            if let alias = readAlias() { frames[top].aliases[alias] = .result(result) }
        } else if frames.count > 1, frames[top].kind == nil, closed.kind == nil || closed.kind == .select, !closed.sources.isEmpty {
            // Further parentheses around a query.
            let result = add(closed)
            frames[top].sources.append(.result(result))
        }
    }

    private mutating func add(_ frame: Frame) -> Int {
        findings.steps += frame.sources.count
        results.append(Result(sources: frame.sources, origin: origin(of: frame.sources), isGroup: frame.isGroup))
        return results.count - 1
    }

    /// The aliases in `(orders o JOIN items i ON …)` name tables of the
    /// statement. The smaller of the two lists is moved, so that a deep nest
    /// does not move all of them at each level.
    private mutating func handOver(_ aliases: [String: Source]) {
        if frames[top].aliases.count < aliases.count {
            let own = frames[top].aliases
            frames[top].aliases = aliases
            frames[top].aliases.merge(own) { _, own in own }
            findings.steps += own.count
        } else {
            frames[top].aliases.merge(aliases) { own, _ in own }
            findings.steps += aliases.count
        }
    }

    private mutating func readWord() {
        let before = tokens.word(position - 1)
        let word = tokens.items[position].word
        let isQualifier = tokens.isSign(".", at: position + 1)
            && (tokens.isName(position + 2) || driver == .sqlserver && tokens.isSign(".", at: position + 2))
        let isQualified = position > 1 && tokens.isSign(".", at: position - 1) && tokens.items[position - 2].kind != .number
        if isQualifier || isQualified { return readName() }
        if frames[top].expectsSource {
            if !RoutineWords.afterSource(driver).contains(word) { return readSource() }
            frames[top].expectsSource = false
        }
        let kind = frames[top].kind
        // SQL Server reserves every word that begins a statement. On the other
        // engines some of them can be the name of a column.
        let canBegin = driver == .sqlserver || kind == nil
        switch word {
        case "SELECT":
            // `INSERT … SELECT` and `UNION SELECT` go on.
            if kind == .insert || RoutineWords.setOperations.contains(before ?? "") {
                frames[top].isAfterCommonTables = true
            }
            begin(.select)
        case "PERFORM" where driver == .postgres && canBegin: begin(.select)
        case "FROM": readFrom(before: before)
        case "JOIN": if before != "FOR" { frames[top].expectsSource = true }
        case "STRAIGHT_JOIN": if frames[top].isInFrom { frames[top].expectsSource = true }
        case "APPLY": if before == "CROSS" || before == "OUTER" { frames[top].expectsSource = true }
        case "USING": readUsing()
        case "INTO": return readInto()
        case "INSERT" where !tokens.isSign("(", at: position + 1): return readInsert()
        case "REPLACE" where [.mysql, .sqlite, .libsql].contains(driver) && before != "OR" && !tokens.isSign("(", at: position + 1):
            return readInsert()
        case "UPDATE": if isStatement(before: before) { return readUpdate() }
        case "DELETE": if isStatement(before: before) { return readDelete() }
        // `INNER LOOP JOIN` of SQL Server names a way to join.
        case "MERGE" where tokens.word(position + 1) == "JOIN", "LOOP" where tokens.word(position + 1) == "JOIN": break
        case "MERGE": return readMerge()
        case "TRUNCATE" where canBegin && !tokens.isSign("(", at: position + 1): return readTruncate()
        case "COPY" where driver == .postgres && canBegin: return readCopy()
        case "CALL" where canBegin && driver != .sqlserver:
            begin(.other)
            return readCall(at: position + 1)
        case "EXEC", "EXECUTE", "PREPARE": return readExecution()
        case "WITH": readWith()
        case "CREATE" where canBegin: return readCreate()
        case "DROP" where canBegin: return readDrop()
        case "FETCH", "MOVE": return readFetch()
        case "GRANT" where canBegin, "REVOKE" where canBegin, "DENY" where driver == .sqlserver: return readGrant()
        case "SET": readSet()
        case "DO" where driver == .postgres && kind == nil && (tokens.isString(position + 1) || tokens.word(position + 1) == "LANGUAGE"):
            return readDo()
        case "DO" where kind == .insert:
            // `ON CONFLICT … DO UPDATE SET` writes the table of the INSERT.
            if tokens.word(position + 1) == "UPDATE" { position += 1 }
        case "IN" where driver == .sqlite || driver == .libsql: return readIn()
        case "FOR":
            // `FOR UPDATE OF a, b` and `FOR XML PATH, ROOT` end the list of the
            // tables, `FOR SYSTEM_TIME` and `USE INDEX FOR JOIN` stand in it.
            if !["SYSTEM_TIME", "JOIN", "ORDER", "GROUP"].contains(tokens.word(position + 1)) { frames[top].isInFrom = false }
        case "CASE":
            if before != "END" {
                frames[top].cases += 1
                openBlocks += 1
            }
        case "THEN": readThen()
        case "END": return readEnd()
        case "BEGIN" where canBegin:
            if driver != .sqlserver || !RoutineWords.beginsNoBlock.contains(tokens.word(position + 1) ?? "") { openBlocks += 1 }
            beginBlock()
        case _ where RoutineWords.endsSources.contains(word):
            frames[top].isInFrom = false
            frames[top].isAssigning = false
        case _ where driver == .sqlserver && StatementBoundaryScanner.transactSQLStatementStarters.contains(word): beginBlock()
        case _ where RoutineWords.blockWords.contains(word) && word != "BEGIN" && !tokens.isSign("(", at: position + 1):
            if frames[top].cases == 0 { beginBlock() }
        default: return readPath()
        }
        position += 1
    }

    /// `FOR UPDATE`, `ON DELETE CASCADE` and `UPDATE(status)` of a trigger are
    /// no statements.
    private func isStatement(before: String?) -> Bool {
        if driver == .sqlserver, tokens.isSign("(", at: position + 1) { return false }
        let next = tokens.word(position + 1)
        if next == "SET" { return false }
        // `SET NOCOUNT ON DELETE FROM orders` are two statements.
        if driver == .sqlserver, before == "ON" { return next != "CASCADE" && next != "NO" }
        return !RoutineWords.beforeNoStatement.contains(before ?? "")
    }

    // MARK: Statements

    /// Begins a statement, or goes on with one: behind the list of a WITH, or
    /// with the SELECT of an INSERT.
    private mutating func begin(_ kind: Kind) {
        if frames[top].isAfterCommonTables {
            frames[top].isAfterCommonTables = false
        } else if frames.count == 1 {
            finishStatement()
        }
        frames[top].kind = kind
        frames[top].isInFrom = false
        frames[top].expectsSource = false
        frames[top].isAssigning = false
        frames[top].expectsAssignment = false
    }

    /// Behind a word such as THEN or LOOP, or one of SQL Server that begins a
    /// statement without tables.
    private mutating func beginBlock() {
        if frames.count == 1 { finishStatement() }
    }

    private mutating func finishStatement() {
        while let frame = frames.popLast() { settle(frame) }
        frames.append(Frame())
        results.removeAll(keepingCapacity: true)
        opening = nil
        usedResults = []
    }

    /// Adds what is only known at the end of a statement.
    private mutating func settle(_ frame: Frame) {
        for target in frame.targets {
            switch target.path.count == 1 ? frame.aliases[key(target.last)] : nil {
            case .table(let place)?: findings.add(place, .writes)
            // Only one can be written this way.
            case .result(let result)?: if frame.targets.count == 1 { write(through: result) }
            case .other?: break
            case nil: write(target)
            }
        }
        // The text ends before SET tells which one is written.
        if frame.isJoinedUpdate, !frame.hasSet { directTables(of: frame.sources).forEach { findings.add($0, .uses) } }
        for name in frame.commonTables { commonTables[name]?.removeLast() }
    }

    /// A result is written, and with it a table that it is made of. When there
    /// are several, it is not told which one, so it is only said that each is
    /// used.
    private mutating func write(through result: Int) {
        switch results[result].origin {
        // No query that can be written has no source, so one was not understood.
        case .unknown: findings.add(gap: .notGiven)
        case .one(let place): findings.add(place, .writes)
        case .several: use(result)
        }
    }

    private mutating func use(_ result: Int) {
        var unread: [Source] = [.result(result)]
        while let source = unread.popLast() {
            findings.steps += 1
            switch source {
            case .table(let place): findings.add(place, .uses)
            case .result(let result): if usedResults.insert(result).inserted { unread += results[result].sources.reversed() }
            case .other: break
            }
        }
    }

    private func origin(of sources: [Source]) -> Result.Origin {
        var origin = Result.Origin.unknown
        for source in sources {
            let next: Result.Origin = switch source {
            case .table(let place): .one(place)
            case .result(let result): results[result].origin
            case .other: .several
            }
            switch (origin, next) {
            case (_, .unknown): continue
            case (.unknown, _): origin = next
            case (.one(let one), .one(let other)) where findings.isSame(one, other): continue
            default: return .several
            }
        }
        return origin
    }

    /// The tables of a joined UPDATE of MySQL, without those that only a query
    /// in its list reads.
    private func directTables(of sources: [Source]) -> [Int] {
        var tables: [Int] = []
        var unread = Array(sources.reversed())
        while let source = unread.popLast() {
            findings.steps += 1
            switch source {
            case .table(let place): tables.append(place)
            case .result(let result) where results[result].isGroup: unread += results[result].sources.reversed()
            default: break
            }
        }
        return tables
    }

    private mutating func write(_ name: Name) {
        if name.path[0].hasPrefix("@") || isChangedRows(name.path) { return setPlaced(name.range) }
        if tokens.isSign("(", at: name.range.upperBound), RunTimeStatements.isTarget(name.last, driver: driver) { return call(name) }
        // Only SQL Server writes through a common table expression.
        if driver == .sqlserver, name.path.count == 1, let result = commonTables[key(name.last)]?.last {
            let place = place(of: name)
            // Which of the two is meant is not told.
            if findings.isKnown(place) {
                findings.add(place, .uses)
                return use(result)
            }
            setPlaced(name.range)
            return write(through: result)
        }
        findings.add(place(of: name), .writes)
    }

    // MARK: Common tables

    private mutating func readWith() {
        let isRecursive = tokens.word(position + 1) == "RECURSIVE"
        let start = isRecursive ? position + 2 : position + 1
        guard commonTableOpening(at: start) != nil else { return }
        if frames.count == 1, frames[0].kind != .insert { finishStatement() }
        // SQL Server has no word for it, and SQLite does not need it
        // (https://learn.microsoft.com/en-us/sql/t-sql/queries/with-common-table-expression-transact-sql,
        // https://www.sqlite.org/lang_with.html).
        frames[top].isRecursive = isRecursive || driver != .postgres && driver != .mysql
        readCommonTable(at: start)
        // `readWord` goes on behind the word it read.
        position -= 1
    }

    /// The `(` of `name (columns) AS (` at `index`. Nil for another WITH, such
    /// as that of a hint.
    private func commonTableOpening(at index: Int) -> Int? {
        guard tokens.isName(index) else { return nil }
        var next = closing(at: index + 1).map { $0 + 1 } ?? index + 1
        guard tokens.word(next) == "AS" else { return nil }
        next += 1
        while ["NOT", "MATERIALIZED"].contains(tokens.word(next)) { next += 1 }
        return tokens.isSign("(", at: next) ? next : nil
    }

    private mutating func readCommonTable(at index: Int) {
        guard let place = commonTableOpening(at: index) else { return }
        let name = key(part(index))
        // From here on the name stands for the result.
        setPlaced(index..<(index + 1))
        aliasNames.insert(name)
        var result: Int?
        // Only then the name stands for itself inside of the parentheses.
        // Otherwise a table of that name is read there.
        if frames[top].isRecursive {
            results.append(Result(isOpen: true))
            define(name, as: results.count - 1)
            result = results.count - 1
        }
        opening = (name, result, place)
        position = place
    }

    private mutating func define(_ name: String, as result: Int) {
        commonTables[name, default: []].append(result)
        frames[top].commonTables.append(name)
    }

    // MARK: Sources

    private mutating func readFrom(before: String?) {
        // `a IS DISTINCT FROM b` compares.
        guard before != "DISTINCT" else { return }
        switch frames[top].kind {
        case .select, .update, .delete: break
        // `total := count(*) FROM orders` of PL/pgSQL. Within parentheses
        // it belongs to a function, as in `extract(year FROM ordered_at)`.
        case nil where frames.count == 1 && isProcedural == true: break
        default: return
        }
        frames[top].isInFrom = true
        frames[top].expectsSource = true
    }

    private mutating func readUsing() {
        guard frames[top].kind == .delete || frames[top].kind == .merge else { return }
        // `JOIN items USING (order_id)` has columns.
        let next = position + 1
        if tokens.isSign("(", at: next), !startsQuery(next + 1), !tokens.isSign("(", at: next + 1) { return }
        frames[top].isInFrom = frames[top].kind == .delete
        frames[top].expectsSource = true
    }

    /// `x IN orders` of SQLite reads the first column of a table
    /// (https://www.sqlite.org/lang_expr.html#the_in_and_not_in_operators).
    private mutating func readIn() {
        position += 1
        guard let name = name(at: position) else { return }
        position = name.range.upperBound
        if tokens.isSign("(", at: position) { return call(name) }
        if name.path.count > 1 || commonTables[key(name.last)]?.last == nil { findings.add(place(of: name), .reads) }
    }

    private mutating func readSource() {
        frames[top].expectsSource = false
        if let word = tokens.word(position), !tokens.isSign(".", at: position + 1) {
            if word == "ONLY" || word == "LATERAL" {
                frames[top].expectsSource = true
                position += 1
                return
            }
            // `ROWS FROM (f(), g())`
            if word == "ROWS", tokens.word(position + 1) == "FROM" {
                position += 2
                return
            }
        }
        guard let name = name(at: position, takesTexts: true) else {
            position += 1
            return
        }
        position = name.range.upperBound
        let close = closing(at: position)
        if tokens.isSign("(", at: position) {
            if !isHint(position + 1) {
                if close != nil { sourceCall = position }
                return call(name)
            }
            // `orders (NOLOCK) o`
            if let close { position = close + 1 }
        }
        var source = Source.other
        if name.path[0].hasPrefix("@") || isChangedRows(name.path) {
            setPlaced(name.range)
        } else if name.path.count == 1, let result = commonTables[key(name.last)]?.last {
            source = .result(result)
            // Inside of its own query it can also be the table of that name.
            if !results[result].isOpen { setPlaced(name.range) }
        } else {
            let place = place(of: name)
            // Whether the first table of an UPDATE is read shows at its SET.
            let isUndecided = frames[top].isJoinedUpdate && !frames[top].hasSet && frames[top].sources.isEmpty
            if !isUndecided { findings.add(place, .reads) }
            source = .table(place)
        }
        frames[top].sources.append(source)
        if let alias = readAlias() { frames[top].aliases[alias] = source }
    }

    private func isHint(_ index: Int) -> Bool {
        driver == .sqlserver && RoutineWords.tableHints.contains(tokens.word(index) ?? "")
    }

    private mutating func readAlias() -> String? {
        if tokens.word(position) == "AS" {
            position += 1
        } else if let word = tokens.word(position), RoutineWords.afterSource(driver).contains(word) {
            return nil
        }
        // SQLite and MySQL take a text for an alias.
        guard tokens.isName(position) || tokens.isString(position) && driver != .postgres else { return nil }
        let alias = key(part(position))
        setPlaced(position..<(position + 1))
        aliasNames.insert(alias)
        position += 1
        return alias
    }

    // MARK: Writing

    /// Goes past what can stand between the word of a statement and its table.
    private mutating func skipModifiers() {
        switch driver {
        case .mysql: while RoutineWords.modifiers.contains(tokens.word(position) ?? "") { position += 1 }
        case .postgres: if tokens.word(position) == "ONLY" { position += 1 }
        case .sqlite, .libsql: if tokens.word(position) == "OR" { position += 2 }
        case .sqlserver where tokens.word(position) == "TOP":
            // `TOP (10) PERCENT`
            position = closing(at: position + 1).map { $0 + 1 } ?? position + 2
            if tokens.word(position) == "PERCENT" { position += 1 }
        default: break
        }
    }

    private mutating func readInsert() {
        begin(.insert)
        position += 1
        skipModifiers()
        if tokens.word(position) == "INTO" { position += 1 }
        // `LOAD DATA … REPLACE INTO TABLE orders`
        if driver == .mysql, tokens.word(position) == "TABLE" { position += 1 }
        guard let name = name(at: position) else { return }
        position = name.range.upperBound
        write(name)
        if tokens.word(position) == "AS" { _ = readAlias() }
        skipColumns(behind: name)
    }

    /// The names in the parentheses behind a table are its columns.
    private mutating func skipColumns(behind name: Name) {
        guard let close = closing(at: position), !startsQuery(position + 1), !tokens.isSign("(", at: position + 1),
              !RunTimeStatements.isTarget(name.last, driver: driver) else { return }
        setPlaced(position..<close)
        position = close + 1
    }

    private mutating func readUpdate() {
        begin(.update)
        frames[top].hasSet = false
        position += 1
        if driver == .sqlserver, tokens.word(position) == "STATISTICS" {
            frames[top].kind = .other
            position += 1
            return
        }
        skipModifiers()
        if driver == .mysql {
            frames[top].isJoinedUpdate = true
            frames[top].isInFrom = true
            frames[top].expectsSource = true
            return
        }
        guard let name = name(at: position) else { return }
        position = name.range.upperBound
        if driver == .sqlserver {
            frames[top].targets.append(name)
        } else {
            write(name)
            _ = readAlias()
        }
    }

    private mutating func readSet() {
        guard frames[top].kind == .update, !frames[top].hasSet else {
            if driver == .sqlserver, frames[top].kind != .merge { beginBlock() }
            return
        }
        frames[top].hasSet = true
        frames[top].isInFrom = false
        guard frames[top].isJoinedUpdate else { return }
        let sources = frames[top].sources
        guard let first = sources.first else { return }
        if case .table(let place) = first {
            findings.add(place, sources.count == 1 ? .writes : .reads)
            if sources.count == 1 { return }
        }
        frames[top].isAssigning = true
        frames[top].expectsAssignment = true
    }

    private mutating func readDelete() {
        begin(.delete)
        position += 1
        skipModifiers()
        if tokens.word(position) == "FROM" { position += 1 }
        if driver == .postgres { skipModifiers() }
        while let name = name(at: position) {
            position = name.range.upperBound
            if driver == .sqlserver || driver == .mysql {
                frames[top].targets.append(name)
            } else {
                write(name)
            }
            // `DELETE a.*, b.* FROM …` of MySQL
            if tokens.isSign(".", at: position), tokens.isSign("*", at: position + 1) { position += 2 }
            guard driver == .mysql, tokens.isSign(",", at: position) else { break }
            position += 1
        }
        _ = readAlias()
    }

    private mutating func readMerge() {
        begin(.merge)
        position += 1
        skipModifiers()
        if tokens.word(position) == "INTO" { position += 1 }
        if driver == .postgres { skipModifiers() }
        guard let name = name(at: position) else { return }
        position = name.range.upperBound
        write(name)
        // `MERGE orders WITH (HOLDLOCK) AS o`
        if tokens.word(position) == "WITH", let close = closing(at: position + 1) { position = close + 1 }
        _ = readAlias()
    }

    private mutating func readTruncate() {
        begin(.other)
        position += 1
        // `ALTER TABLE orders TRUNCATE PARTITION p0`
        guard tokens.word(position) != "PARTITION" else { return }
        if tokens.word(position) == "TABLE" { position += 1 }
        if driver == .postgres { skipModifiers() }
        while let name = name(at: position) {
            position = name.range.upperBound
            write(name)
            if tokens.isSign("*", at: position) { position += 1 }
            guard tokens.isSign(",", at: position) else { return }
            position += 1
            if driver == .postgres { skipModifiers() }
        }
    }

    /// `COPY orders (id) FROM …` writes, `COPY orders TO …` reads.
    private mutating func readCopy() {
        begin(.other)
        position += 1
        guard let name = name(at: position) else { return }
        position = name.range.upperBound
        skipColumns(behind: name)
        switch tokens.word(position) {
        case "FROM": write(name)
        case "TO": findings.add(place(of: name), .reads)
        default: return
        }
        position += 1
    }

    /// INTO outside of an INSERT or a MERGE.
    private mutating func readInto() {
        position += 1
        frames[top].isInFrom = false
        switch driver {
        case .sqlserver:
            // `SELECT … INTO orders_2024` and `OUTPUT … INTO audit`
            guard let name = name(at: position) else { return }
            position = name.range.upperBound
            write(name)
        case .mysql where tokens.word(position) == "TABLE":
            // `LOAD DATA … INTO TABLE orders`
            guard let name = name(at: position + 1) else { return }
            position = name.range.upperBound
            write(name)
        case .mysql: if !["OUTFILE", "DUMPFILE"].contains(tokens.word(position)) { skipVariables() }
        case .postgres where isProcedural == true: skipVariables()
        case .postgres where isProcedural == false:
            var isTemporary = false
            while let word = tokens.word(position), ["LOCAL", "GLOBAL", "TEMP", "TEMPORARY", "UNLOGGED", "TABLE"].contains(word) {
                isTemporary = isTemporary || word.hasPrefix("TEMP")
                position += 1
            }
            guard let name = name(at: position) else { return }
            position = name.range.upperBound
            if isTemporary { makeTemporary(name) }
            write(name)
        // Without the language it can be a variable or a new table, so the name
        // is only named.
        default: break
        }
    }

    /// `INTO STRICT v_total, v_rows[1]`
    private mutating func skipVariables() {
        if tokens.word(position) == "STRICT", tokens.isName(position + 1) { position += 1 }
        while let name = name(at: position) {
            position = name.range.upperBound
            if tokens.isSign("[", at: position) {
                while position < count, !tokens.isSign("]", at: position), !tokens.isSign(";", at: position) { position += 1 }
                if tokens.isSign("]", at: position) { position += 1 }
            }
            guard tokens.isSign(",", at: position) else { return }
            position += 1
        }
    }

    // MARK: Temporary tables

    private mutating func makeTemporary(_ name: Name) {
        let key = temporaryKey(name.path)
        guard !key.isEmpty else { return }
        findings.makeTemporary(key)
        if madeTemporary[key] == nil { madeTemporary[key] = name.range.lowerBound }
    }

    private mutating func readCreate() {
        begin(.other)
        position += 1
        var isTemporary = false
        while let word = tokens.word(position), ["OR", "REPLACE", "LOCAL", "GLOBAL", "TEMP", "TEMPORARY", "UNLOGGED"].contains(word) {
            isTemporary = isTemporary || word.hasPrefix("TEMP")
            position += 1
        }
        guard tokens.word(position) == "TABLE" || isTemporary && tokens.word(position) == "VIEW" else { return }
        position += 1
        while ["IF", "NOT", "EXISTS"].contains(tokens.word(position)) { position += 1 }
        guard let name = name(at: position) else { return }
        position = name.range.upperBound
        if isTemporary { makeTemporary(name) }
        // It is made, which is neither reading nor writing its rows.
        findings.add(place(of: name), .uses)
    }

    private mutating func readDrop() {
        begin(.other)
        position += 1
        let isTemporary = tokens.word(position) == "TEMPORARY"
        if isTemporary { position += 1 }
        guard tokens.word(position) == "TABLE" else { return }
        position += 1
        while ["IF", "EXISTS"].contains(tokens.word(position)) { position += 1 }
        while let name = name(at: position) {
            position = name.range.upperBound
            // The name means the table of the database again.
            if findings.dropTemporary(temporaryKey(name.path)) || isTemporary { setPlaced(name.range) }
            guard tokens.isSign(",", at: position) else { return }
            position += 1
        }
    }

    // MARK: Other statements

    /// `FETCH NEXT FROM c INTO v` reads a cursor. In a query FETCH ends the
    /// rows, as in `FETCH FIRST 5 ROWS ONLY`.
    private mutating func readFetch() {
        var next = position + 1
        while next < position + 6, RoutineWords.fetchDirections.contains(tokens.word(next) ?? "") || tokens.isSign("-", at: next)
            || tokens.items.indices.contains(next) && tokens.items[next].kind == .number || tokens.isVariable(next) {
            next += 1
        }
        if ["FROM", "IN"].contains(tokens.word(next)) {
            next += 1
        } else if tokens.word(next + 1) != "INTO" {
            position += 1
            return
        }
        guard let cursor = name(at: next) else {
            position += 1
            return
        }
        begin(.other)
        position = cursor.range.upperBound
    }

    /// The words up to ON are rights and no statements.
    private mutating func readGrant() {
        begin(.other)
        position += 1
        while position < count, !["ON", "TO", "FROM"].contains(tokens.word(position)), !tokens.isSign(";", at: position) { position += 1 }
    }

    /// `DO LANGUAGE plpgsql $$ … $$`
    private mutating func readDo() {
        let text = tokens.routineText(from: position)
        beginBlock()
        position += 1
        guard case .text(let place)? = text.body else { return }
        // `place` counts from the DO.
        position += place
        if let language = text.language, !RoutineScanner.isSQL(language) {
            findings.add(gap: .otherLanguage(language))
        } else {
            readBody(at: position - 1, isProcedural: text.language == nil || RoutineScanner.isProcedural(text.language) == true)
        }
    }

    private mutating func readThen() {
        let kind = frames[top].kind
        guard frames[top].cases == 0 else { return }
        if kind == .merge {
            // `WHEN MATCHED THEN UPDATE SET` writes the table of the MERGE.
            if ["UPDATE", "DELETE", "INSERT", "DO"].contains(tokens.word(position + 1)) { position += 1 }
        } else {
            beginBlock()
        }
    }

    private mutating func readEnd() {
        let next = tokens.word(position + 1) ?? ""
        if frames[top].cases > 0 {
            frames[top].cases -= 1
        } else if driver != .sqlserver, frames[top].kind != nil {
            // Only a column can have the name here.
            return readPath()
        } else {
            beginBlock()
            // `END IF` and `END LOOP` close what is not counted. On SQL Server
            // the IF behind an END is the next statement.
            if RoutineWords.closedByName.contains(next), driver != .sqlserver || next == "CONVERSATION" {
                position += 2
                return
            }
        }
        openBlocks = max(0, openBlocks - 1)
        position += 1
    }

    // MARK: Calls

    private mutating func readCall(at index: Int) {
        guard let name = name(at: index) else {
            position = index
            return
        }
        position = name.range.upperBound
        call(name, isCertain: true)
    }

    private mutating func readExecution() {
        guard let execution = RunTimeStatements.execution(at: position, in: tokens, isTriggerHead: isTriggerHead) else { return readPath() }
        begin(.other)
        switch execution {
        case .calls(let place): readCall(at: place)
        case .runs(let place):
            position += 1
            runText(at: place)
        case .runsElsewhere(let texts):
            position += 1
            findings.add(gap: .runTimeStatement)
            placeTexts(in: texts)
        case .setsRights: position += 2
        }
    }

    /// - Parameter isCertain: whether CALL or EXEC stands before the name.
    private mutating func call(_ name: Name, isCertain: Bool = false) {
        let runner = RunTimeStatements.runner(name.last, driver: driver)
        // A routine of the user can have such a name too.
        if runner == nil || findings.isListed(name.path) { findings.call(name.path, isCertain: isCertain, isRunTime: isRunTime) }
        let end = name.range.upperBound
        switch runner {
        case nil: break
        // `shop.sys.sp_executesql` runs it in that database.
        case .here? where findings.isHere(name.path):
            var text = tokens.isSign("(", at: end) ? end + 1 : end
            // `sp_executesql @stmt = N'…'`
            if tokens.isVariable(text), tokens.isSign("=", at: text + 1) { text += 2 }
            runText(at: text)
        case .unclear?: findings.add(gap: .runTimeStatement)
        case .here?, .elsewhere?:
            findings.add(gap: .runTimeStatement)
            placeTexts(in: arguments(at: end))
        }
    }

    /// The items between the parentheses at `start`, or those of a procedure
    /// that is called without them.
    private func arguments(at start: Int) -> Range<Int> {
        if tokens.isSign("(", at: start) { return start..<(closing(at: start) ?? start) }
        var end = start
        while end < count {
            if tokens.isVariable(end), tokens.isSign("=", at: end + 1) { end += 2 }
            guard tokens.isName(end) || tokens.isString(end) || tokens.items.indices.contains(end) && tokens.items[end].kind == .number
            else { break }
            end += 1
            if ["OUT", "OUTPUT"].contains(tokens.word(end)) { end += 1 }
            guard tokens.isSign(",", at: end) else { break }
            end += 1
        }
        return start..<min(end, count)
    }

    /// The names in these texts are of no table here.
    private mutating func placeTexts(in range: Range<Int>) {
        // A call inside of another one is a part of its range.
        for index in range where index >= endOfPlacedTexts {
            findings.steps += 1
            if tokens.isString(index) { tokens.items[index].isPlaced = true }
        }
        endOfPlacedTexts = max(endOfPlacedTexts, range.upperBound)
    }

    /// The routine runs a text. Only one that stands there as a whole is read
    /// as a statement: what the server puts together of parts can end within a
    /// name.
    private mutating func runText(at index: Int?) {
        findings.add(gap: .runTimeStatement)
        guard let index, tokens.isWhole(index), depth < PostgresRoutineText.mostNested else { return }
        var pass = RoutineTextPass(tokens.value(index), findings: findings, isProcedural: false, isRunTime: true, depth: depth + 1)
        // Another routine that is only created here does nothing yet, and behind
        // USE a name means the table of another database.
        guard pass.headKind() == nil, !pass.changesDatabase else { return }
        setPlaced(index..<(index + 1))
        pass.run(hasHead: false)
    }

    /// Whether a USE stands in it that is no hint, such as `USE HINT (…)`.
    private var changesDatabase: Bool {
        driver == .sqlserver && tokens.items.indices.contains {
            tokens.word($0) == "USE" && !["HINT", "PLAN"].contains(tokens.word($0 + 1))
        }
    }

    /// Reads the body of a function or of a DO, which is a text of its own.
    private mutating func readBody(at index: Int, isProcedural: Bool?) {
        guard depth < PostgresRoutineText.mostNested else { return findings.add(gap: .notGiven) }
        setPlaced(index..<(index + 1))
        var pass = RoutineTextPass(tokens.value(index), findings: findings, isProcedural: isProcedural, isRunTime: isRunTime, depth: depth + 1)
        pass.parameters = parameters
        pass.run(hasHead: false)
    }

    /// Reads a name where no table is expected: a column, a variable, a
    /// function.
    private mutating func readPath() {
        guard let name = name(at: position) else {
            position += 1
            return
        }
        let before = tokens.word(position - 1)
        position = name.range.upperBound
        if frames[top].expectsAssignment {
            frames[top].expectsAssignment = false
            if name.path.count > 1 {
                frames[top].targets.append(Name(path: Array(name.path.dropLast()), range: name.range))
            } else {
                writeAnyTable()
            }
            return
        }
        // The columns of a key or an index stand in parentheses too, and so do
        // the arguments of a function that is dropped.
        let isNamedOnly = ["REFERENCES", "FUNCTION", "PROCEDURE", "AGGREGATE"].contains(before)
            || before == "ON" && frames[top].kind == .other
        let isCall = tokens.isSign("(", at: position) && !isNamedOnly
        if isCall || driver == .sqlserver && RunTimeStatements.runner(name.last, driver: driver) != nil { call(name) }
    }

    /// `UPDATE orders o JOIN items i … SET total = 1`: the column can be of each
    /// of the tables.
    private mutating func writeAnyTable() {
        guard !frames[top].hasPlainAssignment else { return }
        frames[top].hasPlainAssignment = true
        let tables = directTables(of: frames[top].sources)
        if case .one(let place) = origin(of: tables.map { .table($0) }) {
            findings.add(place, .writes)
        } else {
            tables.forEach { findings.add($0, .uses) }
        }
    }
}

extension String {
    /// PostgreSQL turns only the letters of ASCII into lower case in a name
    /// without quotes
    /// (https://www.postgresql.org/docs/current/sql-syntax-lexical.html#SQL-SYNTAX-IDENTIFIERS).
    fileprivate var foldedByPostgres: String {
        String(decoding: utf8.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 | 0x20 : $0 }, as: UTF8.self)
    }
}
