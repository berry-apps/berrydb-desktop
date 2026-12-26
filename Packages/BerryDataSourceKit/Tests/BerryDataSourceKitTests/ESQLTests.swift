import BerryDriverKit
import Testing

@testable import BerryDataSourceKit

/// Only a query whose every command is known to read counts as a read.
@Suite("What an ES|QL query does")
struct ESQLTests {
    @Test(arguments: [
        "FROM logs | STATS n = COUNT(*) BY service, hour = DATE_TRUNC(1 hour, @timestamp) | SORT n DESC | LIMIT 50",
        "from logs-*,metrics metadata _id\n| where message like \"a|b\" and `odd | name` > 1 | keep a, b",
        "ROW a = \"\"\"text | with \"quotes\" and // no comment\"\"\" | EVAL b = a",
        "ROW a = \"\"\"ends in quotes\"\"\"\"\" | LIMIT 1",
        "ROW a = \"an escaped \\\" | COMPLETION\" | LIMIT 1",
        "FROM logs // | COMPLETION x\n| LIMIT 1",
        "FROM logs /* | COMPLETION x */ | LIMIT 1",
        "FROM <logs-{now/d}> | LIMIT 1",
        "FROM \"logs | odd\" | LIMIT 1",
        "FROM logs | FORK (WHERE a == 1 | LIMIT 5) (WHERE b == 2 | SORT c) | WHERE _fork == \"fork1\"",
        "FROM a, (FROM b | WHERE c > 1) | LIMIT 1",
        "FROM logs | LOOKUP JOIN hosts ON host | INLINE STATS m = MAX(n) BY `host`",
        "FROM logs | ENRICH _coordinator:policy ON a WITH b | GROK m \"%{IP:ip}\"",
        "TS metrics | STATS MAX(RATE(requests)) BY host",
        "SET time_zone = \"Asia/Tokyo\"; FROM logs | LIMIT 1",
        "SHOW INFO",
        // The page of the command names nothing but reading:
        // https://www.elastic.co/docs/reference/query-languages/esql/commands/highlight
        "FROM logs METADATA _score | WHERE MATCH(m, \"fox\") | HIGHLIGHT prefix = \"h_\" MATCH(m, \"fox\") ON m WITH {\"number_of_fragments\": 1}",
        // The names of the functions that call a model, where they are none.
        "FROM docs | WHERE KNN(embedding, [1, 2]) | KEEP embedding, `text_embedding` | SORT embedding",
        "FROM docs | WHERE embedding == \"TEXT_EMBEDDING(\" AND a IN (1, 2) // EMBEDDING(",
        "FROM embedding, (FROM text_embedding | LIMIT 1) | LIMIT 1",
    ])
    func aQueryThatOnlyReadsIsARead(query: String) {
        #expect(ESQL.classify(query).effect == .read)
        #expect(ESQL.isQuery(query))
        #expect(ESQL.startsLikeQuery(query))
    }

    @Test(arguments: [
        // Commands that write, cost money or are not known.
        "FROM logs | INTO copy",
        "FROM logs | COMPLETION c = message WITH {\"inference_id\": \"m\"}",
        "FROM logs | RERANK \"q\" ON message WITH {\"inference_id\": \"m\"}",
        "FROM logs | FORK (WHERE a == 1) (LIMIT 5 | COMPLETION c = m WITH {\"inference_id\": \"m\"})",
        "FROM a, (FROM b | COMPLETION c = m WITH {\"inference_id\": \"m\"})",
        "FROM logs | DENSE_VECTOR message WITH {\"inference_id\": \"m\"}",
        "FROM logs | DECISION a = PREDICATE(\"angry?\") ON message WITH {\"inference_id\": \"m\"}",
        "ROW v = TEXT_EMBEDDING(\"text\", \"m\")",
        "FROM docs | WHERE KNN(v, text_embedding /* x */ (\"text\", \"m\"))",
        "FROM docs | EVAL a = 1+Embedding(\"text\", \"text\", \"m\")",
        "FROM docs | EVAL v = `TEXT_EMBEDDING`(\"text\", \"m\")",
        "FROM docs | FORK (WHERE KNN(v, TEXT_EMBEDDING(\"text\", \"m\"))) (LIMIT 5)",
        "FROM logs | SOMETHING_NEW a",
        "EXPLAIN (FROM logs)",
        // Texts whose end the server could see elsewhere.
        "ROW a = \"no end | LIMIT 1",
        "ROW a = \"one\nline\" | LIMIT 1",
        "ROW a = \"\"\"no end | LIMIT 1",
        "FROM logs | WHERE `no end | LIMIT 1",
        "FROM logs /* no end | LIMIT 1",
        "FROM logs /* a /* b */ | COMPLETION x */ | LIMIT 1",
        "FROM lo`gs | COMPLETION x | LIMIT 1 | EVAL `a` = 1",
        "FROM logs/\"a | LIMIT 1",
        "FROM logs | \"LIMIT\" 1",
        "FROM logs || LIMIT 1 | 5",
        "",
        "// nothing",
    ])
    func everythingElseIsUnknown(query: String) {
        #expect(ESQL.classify(query).effect == .unknown)
    }

    @Test func theJSONOfASearchIsNoESQL() {
        #expect(!ESQL.isQuery(#"{"index": "logs", "query": {"match_all": {}}}"#))
        #expect(!ESQL.isQuery("GET /logs/_search"))
        #expect(!ESQL.isQuery("  \n"))
        #expect(!ESQL.startsLikeQuery("Scroll logs"))
    }

    @Test func theIndexesAreTheNamesAfterFrom() {
        #expect(ESQL("FROM logs-*, \"odd name\" , a:b METADATA _id | WHERE x IN (1, 2)").indexNames == ["logs-*", "odd name", "a:b"])
        #expect(ESQL("SHOW INFO").indexNames.isEmpty)
    }

    @Test func onlyTheLastLimitOfTheQueryItselfCounts() {
        #expect(ESQL("FROM a | LIMIT 5 | FORK (LIMIT 7) (LIMIT 8) | LIMIT 20000").limit == 20_000)
        #expect(ESQL("FROM a | FORK (LIMIT 7) (LIMIT 8)").limit == nil)
    }

    @Test func aNameIsQuotedWhenFromWouldEndIt() {
        #expect(ESQL.query(reading: "logs-2026.01") == "FROM logs-2026.01\n| LIMIT 100")
        #expect(ESQL.sourceName("a=(b)") == "\"a=(b)\"")
        #expect(ESQL.classify(ESQL.query(reading: "a=(b)")).effect == .read)
    }
}
