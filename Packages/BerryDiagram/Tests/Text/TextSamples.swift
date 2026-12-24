import BerryDriverKit

@testable import BerryDiagram

private func ref(_ name: String, _ schema: String? = nil) -> TableRef { TableRef(database: schema, name: name) }

private func column(_ name: String, _ type: String = "int", isNullable: Bool = false, isPrimaryKey: Bool = false) -> ColumnInfo {
    ColumnInfo(name: name, declaredType: type, isNullable: isNullable, defaultValue: nil, isPrimaryKey: isPrimaryKey)
}

/// With the primary key among the unique keys, as a driver reads it.
private func detail(_ table: TableRef, _ columns: [ColumnInfo], unique: [UniqueKey]? = []) -> TableDetail {
    let primaryKey = UniqueKey(name: nil, columns: columns.filter(\.isPrimaryKey).map(\.name))
    return TableDetail(ref: table, columns: columns, indexes: [], foreignKeys: [], uniqueKeys: unique.map { [primaryKey] + $0 })
}

private func key(
    _ name: String?, _ source: TableRef, _ target: TableRef, _ pairs: [(String, String?)], onDelete: ForeignKeyAction? = .noAction,
    onDeleteColumns: [String]? = nil, onUpdate: ForeignKeyAction? = .noAction, isEnforced: Bool? = true,
    isValidated: Bool? = true, matchesPeriod: Bool = false
) -> ForeignKeyConstraint {
    ForeignKeyConstraint(
        source: source, target: target, name: name, ordinal: 0,
        pairs: pairs.map { .init(column: $0.0, referencedColumn: $0.1) }, onDelete: onDelete, onDeleteColumns: onDeleteColumns,
        onUpdate: onUpdate, isEnforced: isEnforced, isValidated: isValidated, matchesPeriod: matchesPeriod
    )
}

/// Schemas for the text formats: what a key can say, and names that mean
/// something in one of the two languages.
extension DiagramSample {
    static let texts = all + [keyStates, hostileNames, words, severalSchemas, sameKeys]

    /// A key of every kind there is.
    static let keyStates: DiagramSample = {
        let parents = ref("parents", "app"), children = ref("children", "app")
        return DiagramSample("states of a key", details: [
            detail(parents, [column("id", isPrimaryKey: true), column("day", "tstzrange"), column("code", "text")], unique: [
                UniqueKey(name: "parents_code_key", columns: ["code"]), UniqueKey(name: nil, columns: ["id", "day"]),
            ]),
            detail(children, [
                column("id", isPrimaryKey: true), column("off"), column("unchecked"), column("unknown", isNullable: true),
                column("hidden"), column("elsewhere"), column("part", isNullable: true), column("tenant"),
                column("during", "tstzrange"), column("vague"), column("code", "text"),
            ], unique: nil),
        ], constraints: [
            key("off_fk", children, parents, [("off", "id")], onDelete: .cascade, isEnforced: false, isValidated: false),
            key("unchecked_fk", children, parents, [("unchecked", "id")], isValidated: false),
            key(nil, children, parents, [("unknown", "id")], onDelete: .setNull, isEnforced: nil, isValidated: nil),
            key("hidden_fk", children, ref(""), [("hidden", nil)]),
            key("elsewhere_fk", children, ref("elsewhere", "other"), [("elsewhere", "id")]),
            key("part_fk", children, parents, [("part", "id"), ("tenant", "day")], onDelete: .setNull, onDeleteColumns: ["part"]),
            key("period_fk", children, parents, [("tenant", "id"), ("during", "day")], matchesPeriod: true),
            key("vague_fk", children, parents, [("vague", nil)]),
            key("code_fk", children, parents, [("code", "code")], onUpdate: .cascade),
        ])
    }()

    /// Each name tries to leave its place in the text.
    static let hostile = [
        "say \"hi\"", "it's", "back\\slash", "line\nbreak", "cr\r\nlf", "}", "a } b {", "]", "%%{init: {\"theme\":\"forest\"}}%%",
        "%% comment", "// comment", "/* comment */", "<b>bold</b>", "<img src=x onerror=alert(1)>", "#quot;", "#35;", "a; b",
        "click a href \"javascript:alert(1)\"", "direction TB", "a direction\tLR", "style x:#fff;", "__proto__", "**strong**",
        "`code`", "$$x^2$$", "\" ||--o{ \"x", "\" int\n  \"y", "'''", "''", "\\", "\\\"", "\u{202E}drawkcab", "zero\u{200B}width",
        "\u{2028}line", "nul\u{0}", "caf\u{E9}", "cafe\u{301}", "\u{FB02}\u{B0}lt\u{B6}\u{DF}", "đơn hàng", "注文", "🙂 table",
        "", " ", "2024", "1", "a.b", "[x](https://example.com)", "- item", "a~b~", "a→b",
    ]

    static let hostileNames: DiagramSample = {
        let root = ref("root")
        let tables = hostile.map { name in
            detail(ref(name), [column(name, "enum('\(name)')", isPrimaryKey: true), column("root id", name)], unique: [
                UniqueKey(name: name, columns: [name, "root id"]),
            ])
        }
        return DiagramSample("hostile names", details: [detail(root, [column("id", isPrimaryKey: true)])] + tables, constraints:
            hostile.map { key($0, ref($0), root, [("root id", "id")]) } + hostile.map { key($0 + "2", ref($0), root, [($0, "id")]) }
                + hostile.map { key($0 + "3", ref($0), ref($0 + "x"), [($0, $0)]) }
        )
    }()

    /// The words of both grammars.
    static let words: DiagramSample = {
        let words = [
            "accDescr", "accTitle", "class", "classDef", "direction", "end", "erDiagram", "many", "one", "only", "optionally",
            "style", "subgraph", "title", "to", "u", "o", "zero", "PK", "pk", "fk", "uk", "pk-id", "Table", "table", "Ref", "ref",
            "Enum", "indexes", "Indexes", "note", "Note", "Project", "TableGroup", "TablePartial", "Records", "checks", "null",
            "not null", "default", "as", "constructor", "TB", "click",
        ]
        return DiagramSample("words", details: words.map { word in
            detail(ref(word), [column("id", isPrimaryKey: true), column(word, word)])
        }, constraints: zip(words, words.dropFirst() + words.prefix(1)).map { child, parent in
            key(child, ref(child), ref(parent), [(child, "id")])
        })
    }()

    static let severalSchemas = DiagramSample("several schemas", details: [
        detail(ref("users", "public"), [column("id", isPrimaryKey: true)]),
        detail(ref("users", "sales"), [column("id", isPrimaryKey: true), column("user_id")]),
        // Two tables whose names read the same with a dot between the parts.
        detail(ref("c", "a.b"), [column("id", isPrimaryKey: true)]),
        detail(ref("b.c", "a"), [column("id", isPrimaryKey: true), column("c_id")]),
    ], constraints: [
        key("users_fk", ref("users", "sales"), ref("users", "public"), [("user_id", "id")]),
        key("c_fk", ref("b.c", "a"), ref("c", "a.b"), [("c_id", "id")]),
    ])

    /// Keys that repeat each other in one way or another.
    static let sameKeys = DiagramSample("keys between the same columns", details: [
        detail(ref("a"), [column("id", isPrimaryKey: true), column("x"), column("y")]),
        detail(ref("b"), [column("id", isPrimaryKey: true), column("x"), column("y")]),
    ], constraints: [
        key("one", ref("a"), ref("b"), [("id", "id")]), key("two", ref("a"), ref("b"), [("id", "id")]),
        key("back", ref("b"), ref("a"), [("id", "id")]), key("itself", ref("a"), ref("a"), [("id", "id")]),
        key("pair", ref("a"), ref("b"), [("x", "x"), ("y", "y")]), key("turned", ref("a"), ref("b"), [("y", "y"), ("x", "x")]),
    ])
}
