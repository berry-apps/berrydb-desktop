import BerryDriverKit

extension SpelledText {
    /// Whether this release writes the relation in front of each column of a
    /// view that reads nothing else, as in `SELECT t.id FROM t`. Up to 15 the
    /// entries `old` and `new` in the range table of a view made the server
    /// take it for a query on several relations; 16 has `SELECT id FROM t`
    /// (https://github.com/postgres/postgres/commit/47bb9db75996232ea71fc1e1888ffb0e70579b54).
    /// Nil where the release is not known.
    static func prefixesColumns(in release: String?) -> Bool? {
        release?.split(separator: ".").first.flatMap { Int($0) }.map { $0 < 16 }
    }

    /// The text of the source, and what both name alike, where two queries of
    /// PostgreSQL say the same once the one of the older release is read
    /// without its column prefixes. Nil where they still differ, and where not
    /// exactly one of `releases` is known to write them.
    static func levelled(
        source: SpelledText, target: SpelledText, by releases: (source: String?, target: String?)
    ) -> (text: String, shared: Set<SchemaComparison.SharedName>)? {
        guard let isSourceOld = prefixesColumns(in: releases.source), let isTargetOld = prefixesColumns(in: releases.target),
              isSourceOld != isTargetOld else { return nil }
        let prefixes = (isSourceOld ? source : target).columnPrefixes
        guard !prefixes.isEmpty else { return nil }
        func kept(_ side: SpelledText, isOld: Bool) -> [Int] { side.pieces.indices.filter { !isOld || !prefixes.contains($0) } }
        func reduced(_ side: SpelledText, to places: [Int]) -> SpelledText {
            SpelledText(pieces: places.map { side.pieces[$0] }, isQuery: side.isQuery)
        }
        let (own, theirs) = (kept(source, isOld: isSourceOld), kept(target, isOld: !isSourceOld))
        guard let (paired, shared) = agreement(reduced(source, to: own), reduced(target, to: theirs)) else { return nil }
        return (source.written(without: Set(paired.map { own[$0] })), shared)
    }

    /// The places of the relation and the dot in front of each column that
    /// PostgreSQL 16 writes without them. None for a text in which the prefix
    /// can say more than the column does.
    ///
    /// Only the outermost query can differ. One inside it, which has a parent
    /// namespace, has the prefixes in every release, also in front of the
    /// columns of the outermost one (`varprefix` in `get_query_def`, the same
    /// in https://github.com/postgres/postgres/blob/REL_15_STABLE/src/backend/utils/adt/ruleutils.c
    /// and https://github.com/postgres/postgres/blob/REL_16_STABLE/src/backend/utils/adt/ruleutils.c).
    /// So an inner query stays as it is, and what differs in it is reported.
    private var columnPrefixes: Set<Int> {
        // The server writes neither a comment nor a dollar quote, and what is
        // inside one is no column.
        guard !pieces.contains(where: { $0.kind == .comment || $0.text.hasPrefix("$") }) else { return [] }
        let (outermost, inner) = levels
        // `a IS DISTINCT FROM b` is a comparison.
        let froms = outermost.filter { word($0) == "from" && word($0 - 1) != "distinct" }
        guard outermost.filter({ word($0) == "select" }).count == 1, froms.count == 1, let from = froms.first,
              !outermost.contains(where: { ["union", "intersect", "except"].contains(word($0)) }),
              let relation = onlyRelation(behind: from) else { return [] }
        let outputs = Set(outermost.filter { $0 < from && word($0) == "as" && isName($0 + 1) }.map { text($0 + 1) })
        /// For each open parenthesis, whether what stands in it is a list to
        /// sort by.
        var sorts = [false]
        var dropped: Set<Int> = []
        for place in pieces.indices {
            switch word(place) {
            case "(": sorts.append(word(place - 1) == "on")
            case ")" where sorts.count > 1: sorts.removeLast()
            // Elsewhere it is a name, which the server writes without quotes.
            case "by" where ["order", "partition", "group"].contains(word(place - 1)): sorts[sorts.count - 1] = word(place - 1) != "group"
            default: break
            }
            guard !inner.contains(place), !(from..<relation.end).contains(place), isPrefix(relation.name, at: place) else { continue }
            // There a bare name means the output column of that name, so 16.5
            // and later keep the prefix
            // (https://www.postgresql.org/docs/release/16.5/).
            if sorts.last == true, outputs.contains(text(place + 2)) { continue }
            dropped.formUnion([place, place + 1])
        }
        return dropped
    }

    /// Whether `name` stands in front of a column here. A schema can have the
    /// name of the relation, and then `t.total(…)`, `::t.mood`, `AS t.doc` and
    /// `COLLATE t.german` name something in it. `t.t` is the column of that
    /// name: the server writes the whole row as `t.*` in every release
    /// (`get_variable` in ruleutils.c).
    private func isPrefix(_ name: String, at place: Int) -> Bool {
        guard text(place) == name, pieces[place].reference == nil, text(place + 1) == ".", isName(place + 2) else { return false }
        guard !["(", "."].contains(text(place + 3)) else { return false }
        return ![".", ":"].contains(text(place - 1)) && !["collate", "as"].contains(word(place - 1))
    }

    /// The name that the columns of the one relation behind FROM have in
    /// front, and where its entry ends. Nil for anything else: a list, a join,
    /// a query, a function, names for the columns or a sample.
    private func onlyRelation(behind from: Int) -> (name: String, end: Int)? {
        var place = from + 1
        if word(place) == "only" { place += 1 }
        guard isName(place) else { return nil }
        if text(place + 1) == ".", isName(place + 2) { place += 2 }
        let clauses = ["where", "group", "having", "window", "order", "limit", "offset", "fetch", "for"]
        if isName(place + 1), !clauses.contains(word(place + 1)) { place += 1 }
        let end = place + 1
        guard end == pieces.count || text(end) == ";" || clauses.contains(word(end)) else { return nil }
        return (text(place), end)
    }

    /// The places outside of all parentheses, and those in the parentheses of
    /// an inner query. The rest, as the arguments of a function, belongs to
    /// the outermost query.
    private var levels: (outermost: [Int], inner: Set<Int>) {
        var outermost: [Int] = []
        var inner: Set<Int> = []
        var open: [Int] = []
        var queries: Set<Int> = []
        for place in pieces.indices {
            switch word(place) {
            case "(": open.append(place)
            case ")":
                if let start = open.popLast(), queries.contains(start) { inner.formUnion(start...place) }
            case "select", "values":
                if let start = open.last { queries.insert(start) }
                fallthrough
            default:
                if open.isEmpty { outermost.append(place) }
            }
        }
        return (outermost, inner)
    }

    /// Empty outside of the text.
    private func text(_ place: Int) -> String { pieces.indices.contains(place) ? pieces[place].text : "" }

    /// The same in lower case. A name in quotes keeps them and equals no
    /// keyword.
    private func word(_ place: Int) -> String { text(place).lowercased() }

    private func isName(_ place: Int) -> Bool {
        pieces.indices.contains(place) && (pieces[place].kind == .word || pieces[place].kind == .quotedName)
    }
}
