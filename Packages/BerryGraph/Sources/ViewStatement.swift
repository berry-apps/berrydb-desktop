import BerryDriverKit
import BerryStore

/// The statement that made a view, which SQL Server and SQLite keep whole. The
/// other engines keep the query alone, and that is no such statement.
///
/// Its head says how it was typed and not what the view is, which is known by
/// its key: after `CREATE OR ALTER VIEW [dbo].[big] AS` SQL Server keeps
/// `CREATE   VIEW [dbo].[big] AS` (observed with SQL Server 2022 and 2025). So
/// everything that compares two texts leaves the head out.
struct ViewStatement {
    /// Those in front of the query, also from inside the head.
    let comments: [String]
    /// CREATE VIEW and the name, without comments.
    let head: [String]
    /// The name without its schema, as it is quoted.
    let name: String
    /// What follows the name: the columns, the options and the query.
    let body: ArraySlice<CatalogToken>

    init?(_ tokens: [CatalogToken]) {
        func next(from place: Int) -> Int? { tokens[place...].firstIndex { $0.kind != .comment } }
        guard let first = next(from: 0), tokens[first].isWord("CREATE") || tokens[first].isWord("ALTER") else { return nil }
        var place = first
        while !tokens[place].isWord("VIEW") {
            guard let after = next(from: place + 1), ["OR", "ALTER", "VIEW"].contains(where: tokens[after].isWord) else { return nil }
            place = after
        }
        guard var last = next(from: place + 1) else { return nil }
        while last + 2 < tokens.count, tokens[last + 1].text == "." { last += 2 }
        guard last + 1 < tokens.count else { return nil }
        comments = tokens[...last].filter { $0.kind == .comment }.map(\.text)
        head = tokens[...last].filter { $0.kind != .comment }.map(\.text)
        name = tokens[last].text
        body = tokens[(last + 1)...]
    }

    init?(_ text: String?) {
        guard let text else { return nil }
        self.init(CatalogToken.all(in: text))
    }

    /// The statement with another head. A comment up to the end of its line
    /// keeps a line of its own.
    func text(head: String) -> String { (comments + ["\(head) \(body.sourceText)"]).joined(separator: "\n") }
}

extension SchemaSnapshot.Object {
    /// For the question whether it changed, so also without the release that
    /// wrote the query.
    var withoutViewHead: Self {
        guard var known = rules, known.viewText != nil else { return self }
        known.viewRelease = nil
        if let statement = ViewStatement(known.viewText) { known.viewText = statement.text(head: "") }
        var object = Self(key: key, definition: definition, rules: known, unread: unread)
        object.unrecorded = unrecorded
        object.listed = listed
        return object
    }
}
