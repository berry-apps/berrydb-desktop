import BerryDriverKit
import BerryStore
import Foundation

/// What differs between the schemas of two databases, object by object.
///
/// It is worked out from two snapshots and nothing else, so a side can as
/// well be a past version or a file. In every change `before` is the source
/// and `after` the target: `removed` is only in the source, `added` only in
/// the target.
public struct SchemaComparison: Sendable, Equatable {
    public enum Side: String, Sendable, CaseIterable { case source, target }

    /// Differences a person can leave out.
    public enum Ignorable: String, Codable, Sendable, CaseIterable {
        case columnOrder = "column_order", comments, collation
        /// The names of constraints and indexes that are otherwise the same.
        case names
        /// That a name is written in upper case on one side and in lower case
        /// on the other, where the engine takes the two for one.
        case nameCase = "name_case"
    }

    /// A table or column that a person says has another name in the target.
    public struct Rename: Codable, Sendable, Hashable {
        /// The schema of the table in the source.
        public let schema: String?
        /// The name of the table in the source.
        public let table: String
        /// Nil when the table itself has another name.
        public let column: String?
        /// The name in the target.
        public let target: String

        public init(schema: String?, table: String, column: String? = nil, target: String) {
            self.schema = schema
            self.table = table
            self.column = column
            self.target = target
        }
    }

    /// What a comparison is made with, and what a saved one keeps.
    public struct Settings: Codable, Sendable, Equatable {
        /// Nil for all. One on each side are compared with each other
        /// whatever they are called.
        public var sourceSchemas: [String]?
        public var targetSchemas: [String]?
        /// The date of the past version on that side, or nil for the present.
        public var sourceRecordedAt: Date?
        public var targetRecordedAt: Date?
        public var ignored: Set<Ignorable>
        public var renames: Set<Rename>
        /// Those that were offered and are none.
        public var declined: Set<Rename>

        public init(
            sourceSchemas: [String]? = nil, targetSchemas: [String]? = nil, ignored: Set<Ignorable> = [],
            renames: Set<Rename> = [], declined: Set<Rename> = []
        ) {
            self.sourceSchemas = sourceSchemas
            self.targetSchemas = targetSchemas
            self.ignored = ignored
            self.renames = renames
            self.declined = declined
        }
    }

    /// Something one side did not give, so that it is not known whether it
    /// differs.
    public struct Gap: Sendable, Hashable {
        public let side: Side
        /// The column, constraint or index, or nil for the object.
        public let part: String?
        /// Named as in `TableRules`, or nil for all of it.
        public let fact: String?

        /// Whether it is a default that was read and is kept back.
        /// - Parameter object: that of its side.
        package func isKeptBackDefault(of object: SchemaSnapshot.Object?) -> Bool {
            let column = object?.definition?.columns.first { $0.name == part }
            return fact == "default" && column?.isDefaultKeptBack == true
        }
    }

    /// A type or function in the schema of one side that the other side names
    /// too, where both sides say the same: `public.citext` in `public` and in
    /// `tenant1`. Whether the other side has one of its own is not known.
    public struct SharedName: Sendable, Hashable {
        /// The side in whose schema it is.
        public let side: Side
        /// With the schema.
        public let name: String
    }

    /// Schemas of one side that the past version or the file on the other side
    /// does not cover. They are left out, since nothing is known of them there.
    public struct Uncovered: Sendable, Equatable {
        /// The side that does not cover them.
        public let side: Side
        public let schemas: [String]
    }

    public enum Outcome: String, Sendable, CaseIterable {
        case onlyInSource, onlyInTarget, different
        /// No difference was found, and something could not be compared.
        case notCompared
        case equal
    }

    public struct Entry: Sendable, Equatable, Identifiable {
        /// The key in the source, or in the target for what is only there.
        public let id: SchemaObjectKey
        public let source: SchemaSnapshot.Object?
        public let target: SchemaSnapshot.Object?
        public let outcome: Outcome
        /// Nil when nothing in it differs.
        public let definition: SchemaDefinitionDiff?
        public let rules: [TableRuleChange]
        public let gaps: [Gap]
        /// Renames to offer, with this entry's table as the one in the source.
        public let suggestions: [Rename]
        public var shared: Set<SharedName> = []
        /// What a past version or a file does not hold. It is not compared, and
        /// unlike a gap no other account and no second try would tell it.
        public var unrecorded: [Gap] = []
        /// The columns whose defaults are the same in all that is given of
        /// them, while a part of both is kept back.
        public var partlyCompared: [String] = []

        public func object(_ side: Side) -> SchemaSnapshot.Object? { side == .source ? source : target }

        /// What differs, in the form the schema history lists changes in. A
        /// comparison has no time, so theirs says nothing.
        public var changes: [GraphReader.ChangeEntry] {
            func entry(_ kind: GraphReader.ChangeEntry.Kind, _ diff: SchemaDefinitionDiff?, _ rules: [TableRuleChange]?) -> GraphReader.ChangeEntry {
                GraphReader.ChangeEntry(
                    at: .distantPast, kind: kind, database: id.database, name: id.name, objectKind: id.kind, diff: diff,
                    relation: nil, rules: rules
                )
            }
            return (definition.map { [entry(.changed, $0, nil)] } ?? []) + (rules.isEmpty ? [] : [entry(.rulesChanged, nil, rules)])
        }

        /// Whether the table or view itself has another comment.
        var hasOtherComment: Bool { rules.contains { $0.part == .table && $0.facts.contains { $0.name == "comment" } } }

        /// Whether more than its own comment differs.
        var differsBesidesComment: Bool {
            definition != nil || rules.contains { $0.part != .table || $0.facts.contains { $0.name != "comment" } }
        }

        /// Its name in the target when that is another one: a rename was
        /// confirmed, or it is written in another case.
        public var targetName: String? {
            guard let source, let target, source.key.name != target.key.name else { return nil }
            return target.key.name
        }
    }

    public enum Failure: Error, Equatable {
        case differentEngines(SchemaSnapshot.Engine, SchemaSnapshot.Engine)
    }

    /// By schema and name.
    public private(set) var entries: [Entry]
    /// The schemas of different names that were compared with each other.
    public let schemaPair: SchemaPair?
    let spelling: ComparablePair
    /// Those that no single table or view tells of.
    private let doubtsOfDatabases: [Doubt]
    public let sourceOrigin: SchemaSnapshot.Origin
    public let targetOrigin: SchemaSnapshot.Origin
    public let uncovered: [Uncovered]

    public func origin(_ side: Side) -> SchemaSnapshot.Origin { side == .source ? sourceOrigin : targetOrigin }

    public struct SchemaPair: Sendable, Equatable {
        public let source: String
        public let target: String
    }

    /// Why it cannot be said that there are no other differences than those
    /// listed. Each needs a line where the result is shown.
    public enum Doubt: Sendable, Equatable {
        /// So many tables and views were not read in full.
        case notRead(Int)
        case shared([SharedName])
        /// The server leaves out what an account has no right to, and it
        /// cannot be told that these accounts see everything.
        case rights([Side])
        /// The databases sort and compare text by different defaults, which
        /// the columns without a collation of their own follow. Nil for one
        /// that was not read.
        case collations(source: String?, target: String?)
        /// The date of a past version is between two checks, and the later one
        /// found changes that can have been there at the date.
        case unchecked(Side, RecordedSchemaSpan)
    }

    /// Whether the target can have tables and views that its server did not
    /// list, since the account does not see everything.
    var mayHideTargets: Bool {
        doubtsOfDatabases.contains { doubt in
            guard case let .rights(sides) = doubt else { return false }
            return sides.contains(.target)
        }
    }

    public var doubts: [Doubt] {
        var doubts: [Doubt] = []
        let open = entries.filter { !$0.gaps.isEmpty && $0.source != nil && $0.target != nil }.count
        if open > 0 { doubts.append(.notRead(open)) }
        doubts += doubtsOfDatabases
        let shared = entries.reduce(into: Set<SharedName>()) { $0.formUnion($1.shared) }
        if !shared.isEmpty { doubts.append(.shared(shared.sorted { $0.name < $1.name })) }
        return doubts
    }

    /// Whether the two can be called the same. The only place that decides
    /// it.
    public var isClean: Bool { !entries.isEmpty && differences == 0 && doubts.isEmpty && isWholeRecord }

    /// Whether everything on both sides was read. Without that there can be
    /// differences beyond those listed.
    public var isComplete: Bool { entries.allSatisfy { $0.gaps.isEmpty || $0.source == nil || $0.target == nil } }

    /// The tables and views on both sides of which a past version or a file
    /// lacks something.
    public var unrecordedCount: Int { entries.filter { !$0.unrecorded.isEmpty && $0.source != nil && $0.target != nil }.count }

    /// The columns, with their tables, whose defaults were compared but for a
    /// part that is kept back on both sides. Such a pair is no difference and
    /// leaves the comparison clean: else no schema with one would be the same
    /// as itself.
    public var partlyComparedDefaults: [String] {
        entries.flatMap { entry in entry.partlyCompared.map(entry.id.path) }
    }

    /// The columns, with their tables, whose defaults were not compared because
    /// a side keeps its own back.
    package var uncomparedDefaults: [String] {
        entries.flatMap { entry -> [String] in
            let gaps = (entry.gaps + entry.unrecorded).filter { $0.isKeptBackDefault(of: entry.object($0.side)) }
            return Set(gaps.compactMap(\.part)).sorted().map(entry.id.path)
        }
    }

    /// The sides that an earlier version of the app read without the comments
    /// of tables and views themselves. Those comments are left out then. It is
    /// told once and not at each table, and does not make a table one that was
    /// not compared: else nothing would be equal to an old version any more.
    public var sidesWithoutTableComments: Set<Side> {
        guard !spelling.source.ignored.contains(.comments) else { return [] }
        return Set(Side.allCases.filter { side in entries.contains { $0.object(side)?.rules?.isWithoutCommentFact == true } })
    }

    /// Whether a past version or a file holds everything that is compared,
    /// but for `sidesWithoutTableComments`.
    public var isWholeRecord: Bool { uncovered.isEmpty && unrecordedCount == 0 }

    public func count(_ outcome: Outcome) -> Int { entries.filter { $0.outcome == outcome }.count }

    /// The object of `entry` as it was compared: without the name of a schema
    /// that is called otherwise on the other side, under the names of the
    /// source, and without the names that the server chose. Its definition
    /// has only the indexes that its rules do not tell of.
    public func compared(_ entry: Entry, on side: Side) -> SchemaSnapshot.Object? {
        guard let object = entry.object(side) else { return nil }
        let rules = spelling.rules(entry.source, entry.target)
        let isSource = side == .source
        let names = (isSource ? spelling.source : spelling.target).serverNames(of: object)
        let own = isSource ? rules.source : rules.target
        var covered = ComparableSpelling.Covered()
        covered.indexes = own != nil
        let definitions = spelling.definitions(entry.source, entry.target, without: covered)
        return SchemaSnapshot.Object(
            key: object.key, definition: isSource ? definitions.source : definitions.target,
            rules: own.map(names.removed), unread: object.unread
        )
    }

    /// The same differences, with the objects of the target as the server gave
    /// them. Beside a past version they are compared in the form of the
    /// history, which has no length of a type on SQL Server and not the names
    /// that a server chose. What changes the target or leads back to it, and
    /// whether it changed since, need the whole.
    ///
    /// - Parameter target: the snapshot that was compared.
    func withWhole(_ target: SchemaSnapshot) -> SchemaComparison {
        let whole = Dictionary(target.objects.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var comparison = self
        comparison.entries = entries.map { entry in
            guard let key = entry.target?.key, var object = whole[key] else { return entry }
            object.listed = nil
            return Entry(
                id: entry.id, source: entry.source, target: object, outcome: entry.outcome, definition: entry.definition,
                rules: entry.rules, gaps: entry.gaps, suggestions: entry.suggestions, shared: entry.shared, unrecorded: entry.unrecorded,
                partlyCompared: entry.partlyCompared
            )
        }
        return comparison
    }

    /// The pairs of tables beyond which no rename is looked for: two databases
    /// that have nothing in common would take long and give nothing.
    static let mostPairs = 40_000

    /// Whether there were too many tables on one side only to look for those
    /// that were renamed.
    public var isWithoutTableRenames: Bool { count(.onlyInSource) * count(.onlyInTarget) > Self.mostPairs }

    public var differences: Int { count(.onlyInSource) + count(.onlyInTarget) + count(.different) }

    // MARK: - Working it out

    public init(source: SchemaSnapshot, target: SchemaSnapshot, settings: Settings = Settings()) throws {
        guard source.engine == target.engine else { throw Failure.differentEngines(source.engine, target.engine) }
        var source = source
        var target = target
        uncovered = Self.align(&source, &target, settings)
        (sourceOrigin, targetOrigin) = (source.origin, target.origin)
        let pair = Self.pair(source, target, settings)
        schemaPair = pair
        let matching = Matching(source, target, pair: pair, settings: settings)
        spelling = matching.spelling
        doubtsOfDatabases = Self.doubts(about: source, target, settings)
        var targets = Dictionary(
            target.objects.map { (matching.place(ofTarget: $0.key), $0) }, uniquingKeysWith: { first, _ in first }
        )
        var entries: [Entry] = []
        for object in source.objects {
            try Task.checkCancellation()
            entries.append(matching.entry(object, targets.removeValue(forKey: matching.place(ofSource: object.key))))
        }
        for object in target.objects where targets[matching.place(ofTarget: object.key)] != nil {
            entries.append(matching.entry(nil, object))
        }
        entries = matching.offeringTableRenames(in: entries)
        self.entries = entries.sorted { one, other in
            let (first, second) = (one.id, other.id)
            if first.database != second.database { return (first.database ?? "") < (second.database ?? "") }
            return first.name == second.name ? first.kind < second.kind : first.name < second.name
        }
    }

    /// On SQL Server the collations are compared column by column, once both
    /// defaults are known.
    private static func doubts(about source: SchemaSnapshot, _ target: SchemaSnapshot, _ settings: Settings) -> [Doubt] {
        var doubts: [Doubt] = []
        if source.engine.hidesObjectsWithoutRights {
            var unsure: [Side] = []
            if source.facts?.seesEverything != true { unsure.append(.source) }
            if target.facts?.seesEverything != true { unsure.append(.target) }
            if !unsure.isEmpty { doubts.append(.rights(unsure)) }
        }
        let one = source.facts?.collation
        let other = target.facts?.collation
        let isUnread = one == nil || other == nil
        let isOpen = switch source.engine {
        case .postgres: isUnread || one != other
        case .sqlserver: isUnread
        case .mysql, .mariadb, .sqlite: false
        }
        if isOpen, !settings.ignored.contains(.collation) { doubts.append(.collations(source: one, target: other)) }
        if let span = source.unchecked { doubts.append(.unchecked(.source, span)) }
        if let span = target.unchecked { doubts.append(.unchecked(.target, span)) }
        return doubts
    }

    /// The two schemas to compare although their names differ.
    static func pair(_ source: SchemaSnapshot, _ target: SchemaSnapshot, _ settings: Settings) -> SchemaPair? {
        let areChosen = settings.sourceSchemas?.count == 1 && settings.targetSchemas?.count == 1
        let schemas: ([String], [String]) = areChosen
            ? (settings.sourceSchemas ?? [], settings.targetSchemas ?? []) : (named(source), named(target))
        guard areChosen || source.engine.schemaIsDatabase, schemas.0.count == 1, schemas.1.count == 1,
              let one = schemas.0.first, let other = schemas.1.first, one != other else { return nil }
        return SchemaPair(source: one, target: other)
    }

    /// A database without a table has its name only where it was asked for.
    private static func named(_ side: SchemaSnapshot) -> [String] { side.schemas.isEmpty ? side.limitedTo ?? [] : side.schemas }
}

/// How the objects of two snapshots are matched and compared.
private struct Matching {
    typealias Comparison = SchemaComparison

    /// Where an object belongs, whichever side it is on. Names are compared
    /// by their characters, as `spelledOut` writes them.
    struct Place: Hashable {
        let schema: String
        let name: String
        let kind: String
    }

    let pair: Comparison.SchemaPair?
    let settings: Comparison.Settings
    let spelling: ComparablePair
    /// The tables, views and columns that differ in the case of their name,
    /// by the key of the object in the source.
    private let cases: [SchemaObjectKey: [Comparison.Rename]]
    private let takesCasesForOne: Bool
    private let origins: (source: SchemaSnapshot.Origin, target: SchemaSnapshot.Origin)

    private var source: ComparableSpelling { spelling.source }
    private var target: ComparableSpelling { spelling.target }

    init(_ one: SchemaSnapshot, _ snapshot: SchemaSnapshot, pair: Comparison.SchemaPair?, settings: Comparison.Settings) {
        self.pair = pair
        self.settings = settings
        origins = (one.origin, snapshot.origin)
        func own(_ schema: String?, in snapshot: SchemaSnapshot) -> ComparableSpelling {
            var side = ComparableSpelling(engine: snapshot.engine, ignored: settings.ignored, ownSchema: schema)
            side.ownDatabase = snapshot.engine == .sqlserver ? snapshot.facts?.database : nil
            side.tellsTableComments = snapshot.objects.contains { $0.rules?.isWithoutCommentFact == false }
            if let database = side.ownDatabase?.lowercased() {
                let namesakes = snapshot.objects.filter { $0.key.database?.lowercased() == database }
                side.objectsInNamesake = Set(namesakes.map { $0.key.name.lowercased() })
            }
            guard let schema else { return side }
            side.ownObjects = Set(snapshot.objects.filter { $0.key.database == schema }.map { $0.key.name.lowercased() })
            return side
        }
        var target = own(pair?.target, in: snapshot)
        func schema(_ rename: Comparison.Rename) -> String? { rename.schema == pair?.source ? pair?.target ?? rename.schema : rename.schema }
        let renames = Self.applicable(settings.renames, to: snapshot, schema)
        var source = own(pair?.source, in: one)
        takesCasesForOne = one.takesCasesForOne && snapshot.takesCasesForOne
        cases = takesCasesForOne ? Self.casePairs(in: one, snapshot, besides: renames, schema) : [:]
        let paired = cases.values.flatMap { $0 }
        // A column in another case is followed in the texts of its own table
        // alone. In a query the word can be a table, an alias or a text, so a
        // view that names such a column counts as different.
        let ambiguous = paired.isEmpty ? [] : Self.spelledTwice(in: one).union(Self.spelledTwice(in: snapshot))
        // A word in a query that is called like a renamed table can also be a
        // column, and `status` would then read as `state`. Where a column of
        // either side has one of the two names, the texts keep theirs, so a
        // view on the table counts as different.
        let confirmed = Set(renames.filter { $0.column == nil })
        let columns = confirmed.isEmpty ? [] : Self.columnNames(in: one).union(Self.columnNames(in: snapshot))
        // The name of each renamed table in the target, for its columns.
        var moved: [ComparableSpelling.Table: String] = [:]
        for rename in renames + paired where rename.column == nil {
            let names = [rename.table, rename.target].map(one.engine.folded)
            let isAmbiguous = ambiguous.contains(names[1]) || (confirmed.contains(rename) && !columns.isDisjoint(with: names))
            target.rename(.init(schema: schema(rename), name: rename.target), to: rename.table, inTexts: !isAmbiguous)
            moved[.init(schema: rename.schema, name: rename.table)] = rename.target
        }
        for rename in renames + paired {
            guard let column = rename.column else { continue }
            let table = moved[.init(schema: rename.schema, name: rename.table)] ?? rename.table
            target.rename(rename.target, of: .init(schema: schema(rename), name: table), to: column)
        }
        // Those of the same default would only be written at every column.
        if one.engine == .sqlserver, let first = one.facts?.collation, let second = snapshot.facts?.collation, first != second {
            (source.defaultCollation, target.defaultCollation) = (first, second)
        }
        if one.engine == .sqlite {
            source.readPrimaryKeys(of: one.objects)
            target.readPrimaryKeys(of: snapshot.objects)
        }
        spelling = ComparablePair(source: source, target: target)
    }

    /// Without the renames that no longer fit the target. One to a name that
    /// something else has there by now would put two things in one place, and
    /// only one of them would be compared.
    private static func applicable(
        _ renames: Set<Comparison.Rename>, to target: SchemaSnapshot, _ schema: (Comparison.Rename) -> String?
    ) -> [Comparison.Rename] {
        struct Name: Hashable { let schema: String?, table: String, column: String? }
        var taken: Set<Name> = []
        for object in target.objects {
            taken.insert(Name(schema: object.key.database, table: object.key.name, column: nil))
            for column in object.definition?.columns ?? [] {
                taken.insert(Name(schema: object.key.database, table: object.key.name, column: column.name))
            }
        }
        var result: [Comparison.Rename] = []
        // The tables first: the columns of a renamed one are looked up under
        // its name in the target.
        func order(_ rename: Comparison.Rename) -> (String, String, String) { (rename.column ?? "", rename.table, rename.target) }
        for rename in renames.sorted(by: { order($0) < order($1) }) {
            let own = schema(rename)
            let table = result.first { $0.column == nil && $0.schema == rename.schema && $0.table == rename.table }?.target ?? rename.table
            let isTable = rename.column == nil
            let old = isTable ? Name(schema: own, table: rename.table, column: nil) : Name(schema: own, table: table, column: rename.column)
            let new = isTable ? Name(schema: own, table: rename.target, column: nil) : Name(schema: own, table: table, column: rename.target)
            guard taken.contains(new), taken.insert(old).inserted else { continue }
            result.append(rename)
        }
        return result
    }

    /// The names, folded, that a schema has in two spellings, as MySQL allows
    /// for tables. In a text each of them means a table of its own.
    private static func spelledTwice(in side: SchemaSnapshot) -> Set<String> {
        struct Name: Hashable { let schema: String?, folded: String }
        var spellings: [Name: Set<String>] = [:]
        for object in side.objects {
            let name = Name(schema: object.key.database, folded: side.engine.folded(object.key.name))
            spellings[name, default: []].insert(object.key.name)
        }
        return Set(spellings.filter { $0.value.count > 1 }.keys.map(\.folded))
    }

    /// Those of all tables and views, folded.
    private static func columnNames(in side: SchemaSnapshot) -> Set<String> {
        Set(side.objects.flatMap { $0.definition?.columns ?? [] }.map { side.engine.folded($0.name) })
    }

    /// The names without an exact partner that have one in another case. MySQL
    /// can have both `Orders` and `orders`, so where a side has two of them
    /// nothing is paired.
    private static func casePairs(
        in one: SchemaSnapshot, _ other: SchemaSnapshot, besides renames: [Comparison.Rename],
        _ schema: (Comparison.Rename) -> String?
    ) -> [SchemaObjectKey: [Comparison.Rename]] {
        let engine = one.engine
        /// Those of `names` that are left, by their folded form.
        func left(_ names: [String], without taken: Set<String>) -> [String: String] {
            let groups = Dictionary(grouping: names) { engine.folded($0) }
            return groups.compactMapValues { group in
                guard group.count == 1, let name = group.first, !taken.contains(name) else { return nil }
                return name
            }
        }
        let theirs = Dictionary(other.objects.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let ofTables = Dictionary(grouping: renames) { ComparableSpelling.Table(schema: $0.schema, name: $0.table) }
        let theirKeys = Dictionary(grouping: other.objects.map(\.key)) { "\($0.kind) \($0.database ?? "")" }
        let ownKeys = Dictionary(grouping: one.objects.map(\.key)) { "\($0.kind) \($0.database ?? "")" }
        let definitions = Dictionary(one.objects.map { ($0.key, $0.definition) }, uniquingKeysWith: { first, _ in first })
        /// The columns of one table and of its counterpart.
        func columns(
            of key: SchemaObjectKey, _ counterpart: SchemaSnapshot.Object?, _ answers: [Comparison.Rename]
        ) -> [Comparison.Rename] {
            guard let new = counterpart?.definition, let old = definitions[key] ?? nil else { return [] }
            let confirmed = answers.filter { $0.column != nil }
            let theirs = left(new.columns.map(\.name), without: Set(confirmed.map(\.target)))
            let own = left(old.columns.map(\.name), without: Set(confirmed.compactMap(\.column)))
            return old.columns.compactMap { column in
                let folded = engine.folded(column.name)
                guard own[folded] == column.name, let match = theirs[folded], match != column.name else { return nil }
                return Comparison.Rename(schema: key.database, table: key.name, column: column.name, target: match)
            }
        }
        var result: [SchemaObjectKey: [Comparison.Rename]] = [:]
        for keys in ownKeys.values {
            guard let first = keys.first else { continue }
            // Where the schema of these has its counterpart.
            let place = schema(Comparison.Rename(schema: first.database, table: "", target: ""))
            let confirmed = renames.filter { $0.column == nil && $0.schema == first.database }
            let candidates = theirKeys["\(first.kind) \(place ?? "")"] ?? []
            let tables = left(candidates.map(\.name), without: Set(confirmed.map(\.target)))
            let own = left(keys.map(\.name), without: Set(confirmed.map(\.table)))
            for key in keys {
                let answers = ofTables[.init(schema: key.database, name: key.name)] ?? []
                var name = answers.first { $0.column == nil }?.target ?? key.name
                var found: [Comparison.Rename] = []
                let folded = engine.folded(key.name)
                if own[folded] == key.name, let match = tables[folded], match != key.name {
                    name = match
                    found.append(.init(schema: key.database, table: key.name, target: match))
                }
                let object = theirs[SchemaObjectKey(database: place, name: name, kind: key.kind)]
                result[key] = found + columns(of: key, object, answers)
            }
        }
        return result.filter { !$0.value.isEmpty }
    }

    func place(ofSource key: SchemaObjectKey) -> Place {
        Place(schema: (key.database ?? "").spelledOut, name: key.name.spelledOut, kind: key.kind)
    }

    func place(ofTarget key: SchemaObjectKey) -> Place {
        let schema = key.database == pair?.target ? pair?.source ?? key.database : key.database
        return Place(
            schema: (schema ?? "").spelledOut, name: target.table(schema: key.database, key.name).spelledOut, kind: key.kind
        )
    }

    func entry(_ first: SchemaSnapshot.Object?, _ second: SchemaSnapshot.Object?) -> Comparison.Entry {
        let comparesComments = spelling.comparesComments(first, second)
        let followsPath = source.engine == .postgres && (origins.source == .history || origins.target == .history)
        let (old, new) = SchemaSnapshot.Object.alike(first, second, followsPath: followsPath)
        let keptBack = spelling.keptBackDefaults(old, new)
        func open(_ object: SchemaSnapshot.Object?, _ side: Comparison.Side) -> [Comparison.Gap] {
            var all = object.map { Self.gaps(in: $0, side) } ?? []
            // It was read, so the object is read whole all the same.
            all += (keptBack.gaps[side] ?? []).map { Comparison.Gap(side: side, part: $0, fact: "default") }
            return comparesComments ? all : all.filter { $0.part != nil || $0.fact != "comment" }
        }
        let own = open(first, .source)
        let theirs = open(second, .target)
        let gaps = (origins.source == .server ? own : []) + (origins.target == .server ? theirs : [])
        let unrecorded = (origins.source == .server ? [] : own) + (origins.target == .server ? [] : theirs)
        let id = first?.key ?? second?.key ?? SchemaObjectKey(database: nil, name: "", kind: "table")
        func make(
            _ outcome: Comparison.Outcome, _ definition: SchemaDefinitionDiff? = nil, _ rules: [TableRuleChange] = [],
            _ suggestions: [Comparison.Rename] = [], _ shared: Set<Comparison.SharedName> = [], _ partly: [String] = []
        ) -> Comparison.Entry {
            Comparison.Entry(
                id: id, source: old, target: new, outcome: outcome, definition: definition, rules: rules, gaps: gaps,
                suggestions: suggestions, shared: shared, unrecorded: unrecorded, partlyCompared: partly
            )
        }
        guard let one = old else { return make(.onlyInTarget) }
        guard let other = new else { return make(.onlyInSource) }

        let (oldRules, newRules, sharedByRules) = spelling.rules(one, other)
        var covered = ComparableSpelling.Covered()
        covered.defaults = source.unreadDefaults(of: one).union(target.unreadDefaults(of: other)).union(keptBack.open)
        if let oldRules, let newRules {
            covered.indexes = true
            covered.keys = oldRules.unknown?.contains("constraints") != true && newRules.unknown?.contains("constraints") != true
        }
        var definition: SchemaDefinitionDiff?
        var suggestions: [Comparison.Rename] = []
        let spelled = spelling.definitions(one, other, without: covered)
        if let old = spelled.source, let new = spelled.target {
            let diff = SchemaDefinition.diff(from: old, to: new).ignoringOrder(settings.ignored.contains(.columnOrder))
            if !diff.isEmpty { definition = diff }
            suggestions = columnRenames(in: diff, old, new, of: one.key, unread: covered.defaults.union(keptBack.single))
        }
        var rules: [TableRuleChange] = []
        if let oldRules, let newRules {
            let ignoresCase = settings.ignored.contains(.nameCase)
            var nameCase = TableRuleChange.NameCase.counts
            if takesCasesForOne { nameCase = ignoresCase ? .ignored : .listed }
            let all = TableRuleChange.all(
                from: oldRules, to: newRules, on: source.engine, names: !settings.ignored.contains(.names),
                comments: !settings.ignored.contains(.comments), validity: true, options: true, made: (source.serverNames(of: one), target.serverNames(of: other)),
                nameCase: nameCase, folded: source.engine.folded
            )
            let oneSided = Set((definition?.columnsAdded ?? []) + (definition?.columnsRemoved ?? []))
            // A column that is on one side only is reported as such.
            let changes = all.filter { !($0.part == .column && $0.name.map(oneSided.contains) == true) }
            rules = covered.keys ? Self.withoutIndexesOfConstraints(changes, on: source.engine) : changes
        }
        if !settings.ignored.contains(.nameCase) {
            for rename in cases[one.key] ?? [] { Self.list(rename, in: &rules) }
        }
        let isDifferent = definition != nil || !rules.isEmpty
        let unchanged: Comparison.Outcome = gaps.isEmpty && unrecorded.isEmpty ? .equal : .notCompared
        let differing = Set((definition?.columnsChanged ?? []).filter { $0.from.defaultValue != $0.to.defaultValue }.map(\.name))
        let partly = keptBack.partly.subtracting(differing).subtracting(covered.defaults).sorted()
        return make(isDifferent ? .different : unchanged, definition, rules, suggestions, sharedByRules.union(spelled.shared), partly)
    }

    /// Lists that a table, view or column is written in another case.
    private static func list(_ rename: Comparison.Rename, in rules: inout [TableRuleChange]) {
        let part: TableRuleChange.Part = rename.column == nil ? .table : .column
        let fact = TableRuleChange.Fact(name: "name", before: rename.column ?? rename.table, after: rename.target, isUnreadable: nil)
        let place = rules.firstIndex { $0.part == part && $0.name == rename.column }
        let known = place.map { rules.remove(at: $0).facts } ?? []
        rules.insert(
            TableRuleChange(part: part, kind: .changed, name: rename.column, relation: nil, facts: [fact] + known), at: place ?? rules.endIndex
        )
    }

    /// A primary key or unique constraint and the index the server keeps for
    /// it are one thing with one name. What only the index has, such as its
    /// order or its type, stays. SQLite makes up the name of such an index
    /// (https://www.sqlite.org/fileformat2.html#intschema).
    private static func withoutIndexesOfConstraints(_ all: [TableRuleChange], on engine: SchemaSnapshot.Engine) -> [TableRuleChange] {
        var changes = all.filter { !($0.part == .index && $0.name?.hasPrefix("sqlite_autoindex_") == true) }
        // MySQL and MariaDB have no unique constraint but the index. One that
        // became unique, or no longer is, tells it by itself, also under the
        // name it had before.
        if engine == .mysql || engine == .mariadb {
            let remade = changes.filter { $0.part == .index && $0.kind == .changed && $0.facts.contains { $0.name == "unique" } }
            let names = Set(remade.compactMap(\.name) + remade.flatMap(\.facts).filter { $0.name == "name" }.compactMap(\.before))
            changes.removeAll { $0.part == .unique && $0.kind != .changed && $0.name.map(names.contains) == true }
        }
        let kinds: Set<TableRuleChange.Part> = [.primaryKey, .unique, .exclusion]
        let keys = changes.filter { kinds.contains($0.part) }
        guard !keys.isEmpty else { return changes }
        return changes.compactMap { change -> TableRuleChange? in
            guard change.part == .index, let key = keys.first(where: { $0.name == change.name && $0.kind == change.kind }) else {
                return change
            }
            guard change.kind == .changed else { return nil }
            var known = Set(key.facts.map(\.name)).union(["unique"])
            // PostgreSQL writes NULLS NOT DISTINCT into the constraint too.
            if known.contains("definition") { known.insert("properties") }
            let facts = change.facts.filter { !known.contains($0.name) }
            guard !facts.isEmpty else { return nil }
            return TableRuleChange(part: .index, kind: .changed, name: change.name, relation: nil, facts: facts)
        }
    }

    // MARK: - What was not read

    fileprivate static func gaps(in object: SchemaSnapshot.Object, _ side: Comparison.Side) -> [Comparison.Gap] {
        func gap(_ part: String?, _ fact: String?) -> Comparison.Gap { .init(side: side, part: part, fact: fact) }
        guard object.unread == nil, object.definition != nil else { return [gap(nil, nil)] }
        guard let rules = object.rules else { return [gap(nil, "rules")] }
        let hidden = Set(rules.unknown ?? [])
        let left = object.unrecorded
        var gaps = (rules.unknown ?? []).map { gap(nil, $0) } + left.subtracting(hidden).sorted().map { gap(nil, $0) }
        if object.key.kind == SchemaObjectKind.view.rawValue, rules.viewText == nil, !hidden.union(left).contains("view_text") {
            gaps.append(gap(nil, "view_text"))
        }
        for column in rules.columns { gaps += (column.unknown ?? []).map { gap(column.name, $0) } }
        for constraint in rules.constraints { gaps += (constraint.unknown ?? []).map { gap(constraint.name, $0) } }
        for index in rules.indexes { gaps += (index.unknown ?? []).map { gap(index.name, $0) } }
        for key in rules.foreignKeys where !left.contains("key_rules") {
            let name = key.name ?? key.columns.joined(separator: ", ")
            if key.referencedTable == nil { gaps.append(gap(name, "references")) }
            if key.onDelete == nil { gaps.append(gap(name, "on_delete")) }
            if key.onUpdate == nil { gaps.append(gap(name, "on_update")) }
        }
        return gaps
    }

    // MARK: - Renames to offer

    /// A column of the source and one of the target that are on one side
    /// only and have the same type, nullability and default. Of several the
    /// one with the most similar name.
    /// - Parameter unread: the columns whose default is not known, so that it
    ///   speaks neither for a rename nor against one.
    private func columnRenames(
        in diff: SchemaDefinitionDiff, _ old: SchemaDefinition, _ new: SchemaDefinition, of table: SchemaObjectKey,
        unread: Set<String>
    ) -> [Comparison.Rename] {
        guard !diff.columnsRemoved.isEmpty, !diff.columnsAdded.isEmpty else { return [] }
        let gone = Set(diff.columnsRemoved)
        let come = Set(diff.columnsAdded)
        var free = new.columns.filter { come.contains($0.name) }
        var renames: [Comparison.Rename] = []
        for column in old.columns where gone.contains(column.name) {
            let alike = free.filter { other in
                let rename = Comparison.Rename(schema: table.database, table: table.name, column: column.name, target: other.name)
                let hasSameDefault = other.defaultValue == column.defaultValue || unread.contains(other.name) || unread.contains(column.name)
                return other.type == column.type && other.nullable == column.nullable && hasSameDefault && !settings.declined.contains(rename)
            }
            let ranked = alike.map { (column: $0, likeness: NameLikeness.of($0.name, column.name)) }
            guard let best = ranked.max(by: { $0.likeness < $1.likeness }) else { continue }
            // Two columns of one type are common; without a likeness of the
            // names only the last pair that is left says something.
            guard best.likeness >= 0.4 || (gone.count == 1 && come.count == 1) else { continue }
            free.removeAll { $0.name == best.column.name }
            renames.append(.init(schema: table.database, table: table.name, column: column.name, target: best.column.name))
        }
        return renames
    }

    func offeringTableRenames(in entries: [Comparison.Entry]) -> [Comparison.Entry] {
        func columns(_ object: SchemaSnapshot.Object?) -> Set<String> { Set((object?.definition?.columns ?? []).map(\.name)) }
        let here = entries.indices.filter { entries[$0].outcome == .onlyInSource }
        var there = entries.indices.filter { entries[$0].outcome == .onlyInTarget }.map { ($0, columns(entries[$0].target)) }
        guard !here.isEmpty, !there.isEmpty, here.count * there.count <= Comparison.mostPairs else { return entries }
        var result = entries
        for index in here {
            let entry = entries[index]
            let own = columns(entry.source)
            let schema = place(ofSource: entry.id).schema
            var best: (place: Int, name: String, share: Double)?
            for (place, other) in there.enumerated() {
                let key = entries[other.0].id
                guard key.kind == entry.id.kind, self.place(ofTarget: key).schema == schema else { continue }
                let share = Double(own.intersection(other.1).count) / Double(max(1, own.union(other.1).count))
                let rename = Comparison.Rename(schema: entry.id.database, table: entry.id.name, target: key.name)
                guard share >= 0.7, share > best?.share ?? 0, !settings.declined.contains(rename) else { continue }
                // Tables of one or two columns are alike by chance.
                guard own.count > 2 || NameLikeness.of(key.name, entry.id.name) >= 0.4 else { continue }
                best = (place, key.name, share)
            }
            guard let best else { continue }
            there.remove(at: best.place)
            let rename = Comparison.Rename(schema: entry.id.database, table: entry.id.name, target: best.name)
            result[index] = Comparison.Entry(
                id: entry.id, source: entry.source, target: nil, outcome: .onlyInSource, definition: nil, rules: [],
                gaps: entry.gaps, suggestions: [rename], unrecorded: entry.unrecorded
            )
        }
        return result
    }
}

extension SchemaSnapshot.Object {
    /// Whether everything of it was read. What its history did not record is
    /// another matter, see `unrecorded`.
    var isReadWhole: Bool {
        Matching.gaps(in: self, .source).allSatisfy { gap in gap.fact.map(unrecorded.contains) == true }
    }

    /// Whether the history holds everything of it that it can. The type of a
    /// generated column on SQLite is never recorded.
    var isRecordedWhole: Bool { unrecorded.subtracting(["generated_type"]).isEmpty }
}

extension SchemaObjectKey {
    /// `public.orders.id`
    func path(ofColumn name: String) -> String { [database, self.name, name].compactMap { $0 }.joined(separator: ".") }
}

extension SchemaDefinitionDiff {
    fileprivate func ignoringOrder(_ isIgnored: Bool) -> SchemaDefinitionDiff {
        guard isIgnored, columnsReordered else { return self }
        return SchemaDefinitionDiff(
            columnsAdded: columnsAdded, columnsRemoved: columnsRemoved, columnsChanged: columnsChanged, columnsReordered: false,
            indexesAdded: indexesAdded, indexesRemoved: indexesRemoved, indexesChanged: indexesChanged
        )
    }
}
