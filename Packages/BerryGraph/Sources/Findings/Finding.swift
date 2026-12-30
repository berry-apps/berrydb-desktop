import BerryDriverKit
import BerryStore
import Foundation

/// Something that a person who takes over a database should know: what was
/// found, how that is known, and which question only somebody else can answer.
///
/// It is worked out anew from the schema and its statistics and not stored.
/// Only the answer of a person is, as an entry with `id`.
public struct Finding: Sendable, Equatable, Identifiable {
    /// Which check found it. An open word: it stands in the store and in
    /// files, so these never change, and a check of a later version is kept.
    public struct Check: RawRepresentable, Codable, Sendable, Hashable {
        public static let keyNearLimit = Check(.keyNearLimit)
        public static let oldTransactionIDs = Check(.oldTransactionIDs)
        public static let constraintOff = Check(.constraintOff)
        public static let constraintUnchecked = Check(.constraintUnchecked)
        public static let indexBroken = Check(.indexBroken)
        public static let noPrimaryKey = Check(.noPrimaryKey)
        public static let rowsWithoutParent = Check(.rowsWithoutParent)
        public static let columnAlwaysEmpty = Check(.columnAlwaysEmpty)
        public static let likelyRelationship = Check(.likelyRelationship)
        public static let keyTypeDiffers = Check(.keyTypeDiffers)
        public static let referenceCycle = Check(.referenceCycle)
        public static let indexRepeated = Check(.indexRepeated)
        public static let indexIdle = Check(.indexIdle)
        public static let foreignKeyUnindexed = Check(.foreignKeyUnindexed)
        public static let upkeepBehind = Check(.upkeepBehind)

        /// Those of this version, in the order of the screen.
        public enum Known: String, Sendable, CaseIterable {
            case keyNearLimit = "key_near_limit"
            case oldTransactionIDs = "old_transaction_ids"
            case constraintOff = "constraint_off"
            case constraintUnchecked = "constraint_unchecked"
            case indexBroken = "index_broken"
            case noPrimaryKey = "no_primary_key"
            case rowsWithoutParent = "rows_without_parent"
            case columnAlwaysEmpty = "column_always_empty"
            case likelyRelationship = "likely_relationship"
            case keyTypeDiffers = "key_type_differs"
            case referenceCycle = "reference_cycle"
            case indexRepeated = "index_repeated"
            case indexIdle = "index_idle"
            case foreignKeyUnindexed = "foreign_key_unindexed"
            case upkeepBehind = "upkeep_behind"

            public var group: Group {
                switch self {
                case .keyNearLimit, .oldTransactionIDs, .constraintOff, .constraintUnchecked, .indexBroken: .stopsWork
                case .noPrimaryKey, .rowsWithoutParent, .columnAlwaysEmpty, .likelyRelationship, .keyTypeDiffers, .referenceCycle: .unanswered
                case .indexRepeated, .indexIdle, .foreignKeyUnindexed, .upkeepBehind: .tidy
                }
            }

            /// Whether it looks at the statistics of the server, and not at the
            /// schema.
            var needsNumbers: Bool {
                switch self {
                case .keyNearLimit, .oldTransactionIDs, .indexIdle, .upkeepBehind: true
                case .constraintOff, .constraintUnchecked, .indexBroken, .noPrimaryKey, .likelyRelationship, .keyTypeDiffers,
                     .referenceCycle, .indexRepeated, .foreignKeyUnindexed, .rowsWithoutParent, .columnAlwaysEmpty: false
                }
            }

            /// Whether it looks at what was counted in the rows, which happens
            /// only when a person asks for it.
            var needsRows: Bool { self == .rowsWithoutParent || self == .columnAlwaysEmpty }
        }

        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(_ known: Known) { rawValue = known.rawValue }

        /// Nil for one of a later version.
        public var known: Known? { Known(rawValue: rawValue) }
    }

    /// What a finding means for the work, the most urgent first.
    public enum Group: Int, Sendable, CaseIterable {
        case stopsWork, unanswered, tidy

        /// In the order of the screen.
        public var checks: [Check] { Check.Known.allCases.filter { $0.group == self }.map { Check($0) } }
    }

    /// What keeps `DROP INDEX` from being offered.
    public enum DropObstacle: Sendable, Equatable, CaseIterable {
        case partitioned, memoryOptimized
        /// It was not read whether the table is one of these.
        case notRead
    }

    /// What was found, with what the words about it need.
    public enum Detail: Sendable, Equatable {
        /// A key whose last number is known. See `SchemaKeyUse`.
        case keyNearLimit(type: String, last: Decimal, limit: Decimal, share: Double, isCycling: Bool)
        case oldTransactionIDs(age: Int64)
        /// Nil for a foreign key.
        case constraintOff(TableRules.Constraint.Kind?)
        /// Nil for a foreign key.
        case constraintUnchecked(TableRules.Constraint.Kind?)
        /// `holdsRows` is true for a clustered index, without which the table
        /// cannot be read.
        case indexBroken(holdsRows: Bool)
        case noPrimaryKey(uniqueKey: [String]?, isEveryColumnNullable: Bool)
        /// Of a foreign key, or of a relationship that a person confirmed, and
        /// then `isDeclared` is false. At least one row has no match in each.
        /// Several are of one place, such as two keys of the same columns.
        case rowsWithoutParent([RelationshipCheck], isDeclared: Bool)
        /// `rows` is how many the table had when all of them were read.
        case columnAlwaysEmpty(rows: Int64)
        case likelyRelationship(target: TableRef, column: String)
        /// `isDeclared` is false where only the names say that the two belong
        /// together.
        case keyTypeDiffers(type: String, key: TableRef, keyColumn: String, keyType: String, isDeclared: Bool)
        case referenceCycle([TableRef])
        /// `by` is the index that does its work too. `isSame` is false when
        /// that one goes on with more columns. `obstacle` is why there is no
        /// statement for an index that would have one in another table.
        case indexRepeated(by: String, isSame: Bool, obstacle: DropObstacle? = nil)
        /// An expression has statistics of its own, which go with the index.
        case indexIdle(IndexUse, hasExpression: Bool)
        /// `target` is nil when the account may not see the table.
        case foreignKeyUnindexed(columns: [String], target: TableRef?)
        /// At least one of its numbers is known.
        case upkeepBehind(SchemaTableHealth)

        /// Nil when the last number is not known, which is a gap and no finding.
        public static func nearLimit(_ use: SchemaKeyUse) -> Detail? {
            guard let last = use.last, let share = use.share else { return nil }
            return .keyNearLimit(type: use.type, last: last, limit: use.limit, share: share, isCycling: use.isCycling)
        }

        var check: Check.Known {
            switch self {
            case .keyNearLimit: .keyNearLimit
            case .oldTransactionIDs: .oldTransactionIDs
            case .constraintOff: .constraintOff
            case .constraintUnchecked: .constraintUnchecked
            case .indexBroken: .indexBroken
            case .noPrimaryKey: .noPrimaryKey
            case .rowsWithoutParent: .rowsWithoutParent
            case .columnAlwaysEmpty: .columnAlwaysEmpty
            case .likelyRelationship: .likelyRelationship
            case .keyTypeDiffers: .keyTypeDiffers
            case .referenceCycle: .referenceCycle
            case .indexRepeated: .indexRepeated
            case .indexIdle: .indexIdle
            case .foreignKeyUnindexed: .foreignKeyUnindexed
            case .upkeepBehind: .upkeepBehind
            }
        }
    }

    /// What was counted in the rows of a relationship that is only guessed. It
    /// proves nothing, so it changes neither the finding nor its `evidence`.
    public struct Counted: Sendable, Equatable {
        public let check: RelationshipCheck
        /// What has changed since. Nil also where nobody can tell.
        public let change: RelationshipCheck.Change?

        public init(check: RelationshipCheck, change: RelationshipCheck.Change? = nil) { (self.check, self.change) = (check, change) }
    }

    public let place: SchemaAnnotation.Place
    public let detail: Detail
    public let evidence: Evidence
    /// Nil where no rows were counted, and for any other finding.
    public internal(set) var counted: Counted?
    /// What an answer was given for, such as the definition of an index. An
    /// answer is old once it differs. Nil where only a number can change,
    /// since every answer would then be old after a day. How far a number has
    /// come that rises to a limit is kept apart, see `usedPercent`.
    public let mark: String?
    /// For the person to read and run, never run by itself.
    public let suggestedSQL: String?
    /// Where that statement would run, since what it does besides differs.
    public let suggestedFor: SchemaSnapshot.Engine?
    /// Under which earlier versions stored a dismissal.
    public let formerIDs: [String]

    public init(
        place: SchemaAnnotation.Place, detail: Detail, evidence: Evidence, mark: String? = nil, suggestedSQL: String? = nil,
        suggestedFor: SchemaSnapshot.Engine? = nil, formerIDs: [String] = []
    ) {
        self.place = place
        self.detail = detail
        self.evidence = evidence
        self.mark = mark
        self.suggestedSQL = suggestedSQL
        self.suggestedFor = suggestedFor
        self.formerIDs = formerIDs
    }

    public var check: Check { Check(detail.check) }

    /// The table to open for it.
    public var table: SchemaObjectKey { place.owner }

    /// The column of that table that it is about. Nil for one about the table,
    /// an index or a constraint.
    public var column: String? { place.isPart ? nil : place.column }

    /// The same as that of the entry with its answer.
    public var id: AnnotationMerge.Conflict.ID { .init(place: place, field: .finding(check)) }
}

/// What a check did not look at, and why.
public struct FindingGap: Codable, Sendable, Equatable {
    public let check: Finding.Check
    public let reason: Evidence.Reason
    /// Nil for all tables.
    public let tables: Int?

    public init(check: Finding.Check, reason: Evidence.Reason, tables: Int? = nil) {
        self.check = check
        self.reason = reason
        self.tables = tables
    }

    /// The reason can be one that a later version stored. The check did not
    /// look all the same, so the gap stays.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        check = try values.decode(Finding.Check.self, forKey: .check)
        reason = (try? values.decode(Evidence.Reason.self, forKey: .reason)) ?? .unknown
        tables = try values.decodeIfPresent(Int.self, forKey: .tables)
    }

    /// One for each reason, by `order`, with the number of tables that have it.
    /// The server can have other words for each table that it refused, so those
    /// of the first stand for all.
    ///
    /// - Parameter reasons: one for each table.
    static func all(of check: Finding.Check.Known, _ reasons: [Evidence.Reason]) -> [FindingGap] {
        var counts: [(reason: Evidence.Reason, tables: Int)] = []
        for reason in reasons {
            let place = counts.firstIndex { count in
                if case .failed = count.reason, case .failed = reason { return true }
                return count.reason == reason
            }
            if let place { counts[place].tables += 1 } else { counts.append((reason: reason, tables: 1)) }
        }
        return counts.sorted { order($0.reason) < order($1.reason) }
            .map { FindingGap(check: .init(check), reason: $0.reason, tables: $0.tables) }
    }

    /// Of a table with several reasons the first of them is said.
    static func order(_ reason: Evidence.Reason) -> Int {
        switch reason {
        case .failed: 0
        case .rowsCheckedInPart: 1
        case .tableChanged: 2
        case .rowsNotChecked: 3
        case .notGiven: 4
        default: 5
        }
    }

    /// Those that `text` holds, as the store keeps them for a reading. Nil when
    /// nobody said, or not in a way that can be read here.
    static func read(_ text: String?) -> [FindingGap]? {
        text.flatMap { try? JSONDecoder().decode([FindingGap].self, from: Data($0.utf8)) }
    }
}
