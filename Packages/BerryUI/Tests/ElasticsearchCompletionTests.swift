import BerryDataSourceKit
import Foundation
import Testing

@testable import BerryUI

@MainActor
@Suite("Completion in the Elasticsearch tab")
struct ElasticsearchCompletionTests {
    private static let indexes = [
        SearchName(name: "logs-app", kind: .dataStream), SearchName(name: "logs-web", kind: .index),
        SearchName(name: "orders", kind: .alias), SearchName(name: "odd=name", kind: .index),
    ]
    private static let fields = [
        SearchField(name: "@timestamp", type: "date"), SearchField(name: "host", type: "keyword"),
        SearchField(name: "host.name", type: "keyword"), SearchField(name: "host.os-type", type: "keyword"),
        SearchField(name: "items", type: "nested"), SearchField(name: "items.sku", type: "keyword"),
        SearchField(name: "message", type: "text"), SearchField(name: "message.raw", type: "keyword"),
    ]

    /// What is suggested at the bar in `marked`, where every index has the
    /// fields above.
    private func items(_ marked: String) -> [CompletionItem] {
        let parts = marked.components(separatedBy: "¦")
        return ElasticsearchCompletion.items(
            in: parts.joined(), utf16Cursor: (parts[0] as NSString).length, indexes: Self.indexes,
            fields: { $0.isEmpty ? [] : Self.fields }
        )
    }

    private func inserts(_ marked: String) -> [String] { items(marked).map(\.insert) }

    // MARK: ES|QL

    @Test func theFirstWordIsASource() {
        #expect(inserts("fr¦") == ["FROM"])
        #expect(inserts("SET a = 1; ro¦") == ["ROW", "FROM"])
    }

    @Test func aCommandComesAfterThePipe() {
        #expect(inserts("FROM logs-app | wh¦") == ["WHERE"])
        #expect(inserts("FROM logs-app\n| FORK (WHERE host == \"a\") (lim¦") == ["LIMIT"])
    }

    /// The popup replaces only the letters behind the last hyphen or dot.
    @Test func onlyTheRestOfANameIsInserted() {
        #expect(inserts("FROM lo¦") == ["logs-app", "logs-web"])
        #expect(inserts("FROM orders, logs-we¦") == ["web"])
        #expect(inserts("FROM logs-app | WHERE host.na¦") == ["name"])
        #expect(inserts("FROM logs-app | KEEP message.¦ | LIMIT 1") == ["raw"])
        #expect(inserts("FROM logs-app | SORT @ti¦") == ["timestamp"])
    }

    @Test func aNameThatIsNotPlainIsQuoted() {
        #expect(inserts("FROM od¦") == ["\"odd=name\""])
        #expect(inserts("FROM logs-app | WHERE host.os¦") == ["`os-type`"])
    }

    @Test func nestedFieldsAreLeftOutOfESQL() {
        #expect(inserts("FROM logs-app | WHERE sku¦").isEmpty)
        #expect(inserts("FROM logs-app | WHERE ite¦").isEmpty)
    }

    @Test func nothingIsSuggestedInTextAndNumbers() {
        #expect(inserts("FROM logs-app | WHERE host == \"mess¦").isEmpty)
        #expect(inserts("FROM logs-app // mess¦").isEmpty)
        #expect(inserts("FROM logs-app | LIMIT me¦").isEmpty)
        #expect(inserts("FROM logs-app METADATA _i¦") == ["_id", "_index"])
    }

    // MARK: The JSON of a search

    @Test func theKeysOfASearch() {
        #expect(inserts(#"{ "ind¦"#) == ["index", "indices_boost"])
        #expect(inserts(#"{ ag¦"#) == [#""aggregations""#, #""aggs""#])
        #expect(inserts(#"{ "op": "scr¦"#) == ["scroll"])
    }

    @Test func theNamesOfIndexes() {
        #expect(inserts(#"{ "index": "lo¦"#) == ["logs-app", "logs-web"])
        #expect(inserts(#"{ "index": "logs-w¦" }"#) == ["web"])
        #expect(inserts(#"{ "index": or¦ }"#) == [#""orders""#])
    }

    @Test(arguments: [
        #"{ "index": "orders", "query": { "term": { "host.na¦"#,
        #"{ "index": "orders", "aggs": { "hosts": { "terms": { "field": "host.na¦" } } } }"#,
        #"{ "index": "orders", "sort": [ { "at": "desc" }, "host.na¦" ] }"#,
        #"{ "index": "orders", "_source": ["message", "host.na¦"#,
    ])
    func fieldsWhereASearchNamesThem(marked: String) {
        #expect(inserts(marked) == ["name"])
    }

    @Test func fieldsKeepWhatIsNested() {
        #expect(inserts(#"{ "index": "orders", "query": { "nested": { "path": "ite¦"#) == ["items", "items.sku"])
    }

    @Test(arguments: [
        #"{ "index": "orders", "query": { "match": { "message": "hos¦"#,
        #"{ "index": "orders", "query": { "hos¦"#,
        #"{ "index": "orders" hos¦"#,
        #"{ "index": "orders", "size": 1 } hos¦"#,
        "",
    ])
    func nothingWhereNoNameBelongs(marked: String) {
        #expect(inserts(marked).isEmpty)
    }

    @Test func theIndexIsReadFromAnUnfinishedText() {
        #expect(ElasticsearchCompletion.indexNames(in: #"{ "index": "logs-app, orders", "query": { "te"#) == ["logs-app", "orders"])
        #expect(ElasticsearchCompletion.indexNames(in: "FROM logs-*, orders | WH") == ["logs-*", "orders"])
        #expect(ElasticsearchCompletion.indexNames(in: "{ ").isEmpty)
    }

    /// An index can have several thousand fields.
    @Test func theListIsShortAndStartsWithWhatWasTyped() {
        let fields = (0..<5_000).map { SearchField(name: "a.field\($0)", type: "long") }
            + [SearchField(name: "field", type: "long"), SearchField(name: "fields", type: "long")]
        let text = "FROM logs-app | KEEP field"
        let found = ElasticsearchCompletion.items(
            in: text, utf16Cursor: (text as NSString).length, indexes: [], fields: { _ in fields }
        )
        #expect(found.count == ElasticsearchCompletion.limit)
        #expect(found.first?.insert == "fields")
    }
}

/// Lists one index, whose fields can be counted, and answers once told to.
private actor NamingConnection: SearchNaming {
    private struct Introspector: DataSourceIntrospector {
        func collections() async throws -> [CollectionRef] { [] }
        func inferredSchema(of collection: CollectionRef, sampleSize: Int) async throws -> [String: String] { [:] }
    }

    nonisolated let id = UUID()
    private(set) var asked: [String] = []
    private let isAllowed: Bool
    init(isAllowed: Bool = true) { self.isAllowed = isAllowed }

    func searchNames() async throws -> [SearchName] {
        asked.append("")
        guard isAllowed else { throw DataSourceError.queryFailed("not allowed") }
        return [SearchName(name: "logs", kind: .index)]
    }

    func fields(of index: String) async throws -> [SearchField] {
        asked.append(index)
        return [SearchField(name: "host", type: "keyword"), SearchField(name: index, type: "long")]
    }

    func listCollections() async throws -> [CollectionRef] { [] }
    func createCollection(_ ref: CollectionRef, options: BerryDocument) async throws {}
    nonisolated func query(_ request: DataSourceQuery) -> AsyncThrowingStream<DataSourceEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func write(_ change: DataSourceChangeSet) async throws -> DataSourceWriteResult { DataSourceWriteResult(affectedCount: 0) }
    nonisolated func cancelCurrentQuery() {}
    nonisolated var introspector: any DataSourceIntrospector { Introspector() }
    func ping() async -> Bool { true }
    func close() async {}
}

@MainActor
@Suite("Names kept for the completion of a search connection")
struct SearchNamesTests {
    @Test func eachListIsReadOnce() async {
        let connection = NamingConnection(), names = SearchNames()
        for _ in 0..<3 { await names.read(["logs", "log", "log*", "a/b*"], on: connection) }
        #expect(await connection.asked == ["", "logs", "log*"])
        #expect(names.indexes.map(\.name) == ["logs"])
        #expect(names.fields(of: ["logs"]).map(\.name) == ["host", "logs"])
        #expect(names.fields(of: ["logs", "log*"]).map(\.name) == ["host", "logs", "log*"])
        #expect(names.fields(of: ["unread"]).isEmpty)
    }

    @Test func twoReadersAskOnce() async {
        let connection = NamingConnection(), names = SearchNames()
        async let one: Void = names.read(["logs"], on: connection)
        async let other: Void = names.read(["logs"], on: connection)
        _ = await (one, other)
        #expect(await connection.asked == ["", "logs"])
        #expect(!names.fields(of: ["logs"]).isEmpty)
    }

    @Test func aRefusalIsNotAskedForAgain() async {
        let connection = NamingConnection(isAllowed: false), names = SearchNames()
        for _ in 0..<3 { await names.read(["logs"], on: connection) }
        #expect(await connection.asked == [""])
        #expect(names.indexes.isEmpty)
    }
}
