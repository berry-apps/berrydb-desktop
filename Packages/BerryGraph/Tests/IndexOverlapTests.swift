import BerryDriverKit
import Testing

@testable import BerryGraph

@Suite("Indexes that do the same work")
struct IndexOverlapTests {
    private typealias Index = TableRules.Index

    private static func index(
        _ name: String, _ parts: [Index.Part], method: String? = "btree", isUnique: Bool = false, _ change: (inout Index) -> Void = { _ in }
    ) -> Index {
        var index = Index(name: name, method: method, isUnique: isUnique, parts: parts)
        change(&index)
        return index
    }

    private static let a = Index.Part("a"), b = Index.Part("b"), c = Index.Part("c")

    /// As `index<by`, or `index=by` where the two are the same.
    private static func repeated(_ indexes: [Index], _ constraints: [TableRules.Constraint] = []) -> [String] {
        IndexOverlap.repeated(in: TableRules(constraints: constraints, indexes: indexes))
            .map { "\($0.index.name)\($0.isSame ? "=" : "<")\($0.by.name)" }
    }

    @Test(arguments: ["btree", "BTREE", "NONCLUSTERED", nil])
    func theFirstColumnsOfALongerIndexAreRepeated(method: String?) {
        let short = Self.index("short", [Self.a], method: method), long = Self.index("long", [Self.a, Self.b], method: method)
        #expect(Self.repeated([short, long]) == ["short<long"])
        #expect(Self.repeated([Self.index("other", [Self.b], method: method), long]).isEmpty)
    }

    @Test(arguments: ["hash", "NONCLUSTERED HASH", "gin"])
    func anIndexWithoutAnOrderIsRepeatedOnlyByTheSame(method: String) {
        let one = Self.index("one", [Self.a], method: method)
        #expect(Self.repeated([one, Self.index("two", [Self.a, Self.b], method: method)]).isEmpty)
        #expect(Self.repeated([one, Self.index("two", [Self.a], method: method)]) == ["two=one"])
    }

    @Test(arguments: ["gist", "brin", "FULLTEXT", "SPATIAL", "NONCLUSTERED COLUMNSTORE"])
    func aKindWhoseDefinitionIsNotWholeIsLeftOut(method: String) {
        #expect(Self.repeated([Self.index("one", [Self.a], method: method), Self.index("two", [Self.a], method: method)]).isEmpty)
    }

    @Test func ofSeveralThatAreTheSameOneStays() {
        let same = ["three", "one", "two"].map { Self.index($0, [Self.a]) }
        #expect(Self.repeated(same) == ["three=one", "two=one"])
        // The one that stays is never one that another index repeats.
        let chain = [Self.index("a", [Self.a]), Self.index("ab", [Self.a, Self.b]), Self.index("abc", [Self.a, Self.b, Self.c])]
        #expect(Self.repeated(chain) == ["a<abc", "ab<abc"])
    }

    @Test func uniqueIndexIsNotRepeatedByALongerOne() {
        let unique = Self.index("key", [Self.a], isUnique: true)
        #expect(Self.repeated([unique, Self.index("long", [Self.a, Self.b], isUnique: true)]).isEmpty)
        // The same columns without UNIQUE do less, so only that one goes.
        #expect(Self.repeated([unique, Self.index("plain", [Self.a])]) == ["plain=key"])
        #expect(Self.repeated([unique, Self.index("other", [Self.a], isUnique: true)]) == ["other=key"])
        let nullsAreEqual = Self.index("other", [Self.a], isUnique: true) { $0.properties = ["NULLS NOT DISTINCT"] }
        #expect(Self.repeated([unique, nullsAreEqual]).isEmpty)
    }

    @Test func partialIndexesWithTwoConditionsAreNotRepeated() {
        let open = Self.index("open", [Self.a]) { $0.filter = "(state = 1)" }
        let closed = Self.index("closed", [Self.a]) { $0.filter = "(state = 2)" }
        #expect(Self.repeated([open, closed, Self.index("all", [Self.a])]).isEmpty)
        #expect(Self.repeated([open, Self.index("wide", [Self.a, Self.b]) { $0.filter = "(state = 1)" }]) == ["open<wide"])
    }

    @Test(arguments: [TableRules.Constraint.Kind.primaryKey, .unique, .exclusion])
    func indexOfAConstraintIsNeverRepeated(kind: TableRules.Constraint.Kind) {
        let own = Self.index("orders_key", [Self.a], isUnique: kind != .exclusion), long = Self.index("a_long", [Self.a, Self.b])
        let same = Self.index("a_same", [Self.a], isUnique: kind != .exclusion)
        let constraint = TableRules.Constraint(name: "orders_key", kind: kind, columns: ["a"])
        // The other one goes, although it comes first by name.
        #expect(Self.repeated([own, same], [constraint]) == ["a_same=orders_key"])
        #expect(Self.repeated([own, long], [constraint]).isEmpty)
    }

    @Test func anIndexWithAnotherDutyIsNeverRepeated() {
        let long = Self.index("long", [Self.a, Self.b])
        for name in ["PRIMARY", "sqlite_autoindex_orders_1"] { #expect(Self.repeated([Self.index(name, [Self.a]), long]).isEmpty) }
        let clustered = [Self.index("one", [Self.a], method: "CLUSTERED"), Self.index("two", [Self.a, Self.b], method: "NONCLUSTERED")]
        #expect(Self.repeated(clustered).isEmpty)
        for property in ["REPLICA IDENTITY", "CLUSTER"] {
            #expect(Self.repeated([Self.index("one", [Self.a]) { $0.properties = [property] }, long]).isEmpty)
        }
    }

    @Test func descendingPartIsAnotherIndex() {
        let long = Self.index("long", [Self.a, Self.b])
        for options in ["DESC", "COLLATE \"C\"", "text_pattern_ops", "(10)"] {
            #expect(Self.repeated([Self.index("short", [.init("a", options: options)]), long]).isEmpty)
        }
        #expect(Self.repeated([Self.index("short", [.init("a", isExpression: true)]), long]).isEmpty)
    }

    @Test func includedColumnsHaveToBeInTheOther() {
        let short = Self.index("short", [Self.a]) { $0.included = ["b"] }
        #expect(Self.repeated([short, Self.index("long", [Self.a, Self.c])]).isEmpty)
        #expect(Self.repeated([short, Self.index("long", [Self.a, Self.b])]) == ["short<long"])
        #expect(Self.repeated([short, Self.index("more", [Self.a]) { $0.included = ["c", "b"] }]) == ["short<more"])
        #expect(Self.repeated([Self.index("one", [Self.a]) { $0.included = ["b", "c"] }, Self.index("two", [Self.a]) { $0.included = ["c", "b"] }])
            == ["two=one"])
    }

    @Test func whatIsNotKnownOrNotUsedIsLeftOut() {
        let long = Self.index("long", [Self.a, Self.b])
        #expect(Self.repeated([Self.index("short", [Self.a]) { $0.unknown = ["filter"] }, long]).isEmpty)
        #expect(Self.repeated([Self.index("short", [Self.a]) { $0.isValid = false }, long]).isEmpty)
        #expect(Self.repeated([Self.index("short", [Self.a]), Self.index("long", [Self.a, Self.b]) { $0.isValid = false }]).isEmpty)
        // The text of an expression that was not understood is empty.
        let unread = ["one", "two"].map { Self.index($0, [.init("", isExpression: true)]) }
        #expect(Self.repeated(unread).isEmpty)
    }

    // MARK: Spare ones

    @Test func anIndexThatServesSomethingIsNotSpare() {
        let key = TableRules.ForeignKey(columns: ["b", "a"], referencedColumns: ["x", "y"])
        let rules = TableRules(constraints: [.init(name: "orders_key", kind: .unique, columns: ["c"])], foreignKeys: [key])
        let d = TableRules.Index.Part("d")
        #expect(IndexAdvisor.isSpare(Self.index("plain", [d]), in: rules))
        #expect(!IndexAdvisor.isSpare(Self.index("unique", [d], isUnique: true), in: rules))
        #expect(!IndexAdvisor.isSpare(Self.index("orders_key", [Self.c]), in: rules))
        #expect(!IndexAdvisor.isSpare(Self.index("rows", [Self.c], method: "CLUSTERED"), in: rules))
        // In any order, and also with more columns behind them.
        #expect(!IndexAdvisor.isSpare(Self.index("serving", [Self.a, Self.b, Self.c]), in: rules))
        // The server may look through it all the same, and through one with one
        // of the columns alone or behind another one.
        #expect(!IndexAdvisor.isSpare(Self.index("some", [Self.a, Self.b]) { $0.filter = "(a IS NOT NULL)" }, in: rules))
        #expect(!IndexAdvisor.isSpare(Self.index("narrow", [Self.b]), in: rules))
        #expect(!IndexAdvisor.isSpare(Self.index("behind", [d, Self.a]), in: rules))
        // It finds no rows by a column that is only kept with the entries.
        #expect(IndexAdvisor.isSpare(Self.index("including", [d]) { $0.included = ["a"] }, in: rules))
    }

    @Test(arguments: ["constraints", "foreign_keys", "indexes"])
    func nothingIsSpareWhereTheRulesAreNotWhole(part: String) {
        #expect(!IndexAdvisor.isSpare(Self.index("plain", [Self.a]), in: TableRules(unknown: [part])))
    }
}
