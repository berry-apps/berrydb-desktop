import BerryDriverKit
import Testing

@testable import BerryDiagram

/// A schema to lay out, written by hand for one difficulty of the layout or
/// for the look of a real one.
struct DiagramSample: Sendable, CustomTestStringConvertible {
    let name: String
    let details: [TableDetail]
    let constraints: [ForeignKeyConstraint]

    var testDescription: String { name }
    var model: DiagramModel { DiagramModel(details: details, constraints: constraints) }

    init(_ name: String, _ tables: [SampleTable]) {
        self.name = name
        details = tables.map(\.detail)
        constraints = tables.flatMap(\.constraints)
    }

    init(_ name: String, details: [TableDetail], constraints: [ForeignKeyConstraint]) {
        (self.name, self.details, self.constraints) = (name, details, constraints)
    }

    /// The same with other keys enforced, by the index of the key.
    func with(isEnforced: (Int) -> Bool) -> DiagramSample {
        DiagramSample(name, details: details, constraints: constraints.enumerated().map { index, key in
            ForeignKeyConstraint(
                source: key.source, target: key.target, ordinal: key.ordinal, pairs: key.pairs, onDelete: key.onDelete,
                isEnforced: isEnforced(index), isValidated: key.isValidated
            )
        })
    }
}

/// A table in short: `id*` is a column of the primary key, `x!` a unique
/// one, `x?` one that may be null.
struct SampleTable: Sendable {
    struct Key: Sendable {
        let columns: [String]
        let parent: String
        let parentColumns: [String]
        var onDelete: ForeignKeyAction?
    }

    let detail: TableDetail
    let constraints: [ForeignKeyConstraint]

    /// As in the sample database of the app.
    private static func type(of column: String) -> String {
        if ["quantity", "rating", "lead_time_days"].contains(column) { return "INTEGER" }
        if ["price", "unit_price", "unit_cost", "amount"].contains(column) { return "REAL" }
        return column == "id" || column.hasSuffix("_id") ? "INTEGER" : "TEXT"
    }

    init(_ name: String, _ columns: [String], unique: [[String]] = [], keys: [Key] = []) {
        let infos = columns.map { text in
            let column = String(text.prefix { !"*!?".contains($0) })
            return ColumnInfo(
                name: column, declaredType: Self.type(of: column),
                isNullable: text.contains("?"), defaultValue: nil, isPrimaryKey: text.contains("*")
            )
        }
        let ref = TableRef(name: name)
        let primaryKey = infos.filter(\.isPrimaryKey).map(\.name)
        let uniqueColumns = zip(infos, columns).filter { $0.1.contains("!") }.map { [$0.0.name] }
        detail = TableDetail(
            ref: ref, columns: infos, indexes: [], foreignKeys: [],
            uniqueKeys: ([primaryKey] + uniqueColumns + unique).filter { !$0.isEmpty }.map { UniqueKey(name: nil, columns: $0) }
        )
        constraints = keys.enumerated().map { ordinal, key in
            ForeignKeyConstraint(
                source: ref, target: TableRef(name: key.parent), ordinal: ordinal,
                pairs: zip(key.columns, key.parentColumns).map { .init(column: $0, referencedColumn: $1) },
                onDelete: key.onDelete, isEnforced: true, isValidated: true
            )
        }
    }
}

private func key(
    _ columns: String..., to parent: String, _ parentColumns: [String] = ["id"], onDelete: ForeignKeyAction? = .noAction
) -> SampleTable.Key {
    SampleTable.Key(columns: columns, parent: parent, parentColumns: parentColumns, onDelete: onDelete)
}

/// A table whose key columns are named after their parents.
private func table(_ name: String, _ parents: [String] = [], _ more: [String] = []) -> SampleTable {
    SampleTable(
        name, ["id*"] + parents.map { "\($0)_id" } + more,
        keys: parents.map { key("\($0)_id", to: $0) }
    )
}

extension DiagramSample {
    static let all: [DiagramSample] = [
        chain, crossedPorts, swappedRows, wideTable, ring(3), ring(200), hub(children: 20), hub(children: 40), hub(parents: 20),
        selfReference, twoKeysToOneTable, compositeKey, sharedKeyColumn, threeParts, sampleDatabase, shop,
        generated(tables: 60, keys: 90, seed: 7), generated(tables: 200, keys: 300, seed: 11),
    ]

    static let chain = DiagramSample("chain", [
        table("a"), table("b", ["a"]), table("c", ["b"]), table("d", ["c"]), table("e", ["d"]),
    ])

    /// Both tables on the right refer to both on the left, and list their
    /// keys in opposite orders.
    static let crossedPorts = DiagramSample("crossed ports", [
        table("left_a"), table("left_b"),
        table("right_a", ["left_a", "left_b"]), table("right_b", ["left_b", "left_a"]),
    ])

    /// Three keys between two tables whose columns are in opposite orders.
    /// With the middle line level, the first and the last each start at the
    /// height where the other ends.
    static let swappedRows = DiagramSample("swapped rows", [
        SampleTable("devices", ["id*", "serial!", "label!"]),
        SampleTable("readings", ["id*", "device_label", "device_serial", "device_id"], keys: [
            key("device_id", to: "devices"), key("device_serial", to: "devices", ["serial"]),
            key("device_label", to: "devices", ["label"]),
        ]),
    ])

    /// 200 columns, 60 of them foreign keys, to 60 tables.
    static let wideTable: DiagramSample = {
        let parents = (0..<60).map { "lookup_\(padded($0, 2))" }
        return DiagramSample("wide table", parents.map { table($0, [], ["label"]) } + [
            table("facts", parents, (0..<139).map { "measure_\(padded($0, 3))" }),
        ])
    }()

    static func ring(_ count: Int) -> DiagramSample {
        DiagramSample("ring of \(count)", (0..<count).map { index in
            table("t\(padded(index, 3))", ["t\(padded((index + count - 1) % count, 3))"])
        })
    }

    static func hub(children: Int) -> DiagramSample {
        DiagramSample("hub with \(children) children", [table("hub", [], ["name", "note?"])] + (0..<children).map {
            table("child_\(padded($0, 2))", ["hub"], ["name", "amount"])
        })
    }

    static func hub(parents: Int) -> DiagramSample {
        let names = (0..<parents).map { "parent_\(padded($0, 2))" }
        return DiagramSample("hub with \(parents) parents", names.map { table($0, [], ["name"]) } + [table("hub", names)])
    }

    static let selfReference = DiagramSample("self-reference", [
        SampleTable("employees", ["id*", "manager_id?", "mentor_id?"], keys: [
            key("manager_id", to: "employees"), key("mentor_id", to: "employees"),
        ]),
        table("badges", ["employees"]),
    ])

    static let twoKeysToOneTable = DiagramSample("two keys to one table", [
        table("addresses"),
        SampleTable("orders", ["id*", "shipping_id", "billing_id?"], keys: [
            key("shipping_id", to: "addresses"), key("billing_id", to: "addresses"),
        ]),
    ])

    static let compositeKey = DiagramSample("key of two columns", [
        SampleTable("flights", ["number*", "day*", "gate"]),
        SampleTable("seats", ["id*", "note?", "flight_number", "flight_day"], keys: [
            key("flight_number", "flight_day", to: "flights", ["number", "day"]),
        ]),
    ])

    /// Every key includes the column of the tenant, so its row has several
    /// lines, on the right and on the left and in a loop.
    static let sharedKeyColumn = DiagramSample("shared key column", [
        SampleTable("tenants", ["id*"]),
        SampleTable("customers", ["tenant_id*", "id*", "referrer_id?"], keys: [
            key("tenant_id", to: "tenants"), key("tenant_id", "referrer_id", to: "customers", ["tenant_id", "id"]),
        ]),
        SampleTable("products", ["tenant_id*", "id*"], keys: [key("tenant_id", to: "tenants")]),
        SampleTable("orders", ["tenant_id*", "id*", "customer_id", "product_id"], keys: [
            key("tenant_id", to: "tenants"), key("tenant_id", "customer_id", to: "customers", ["tenant_id", "id"]),
            key("tenant_id", "product_id", to: "products", ["tenant_id", "id"]),
        ]),
    ])

    static let threeParts = DiagramSample("three parts", [
        table("authors"), table("books", ["authors"]), table("loans", ["books"]),
        table("rooms"), table("bookings", ["rooms"]),
        table("settings"),
    ])

    /// The tables of the sample database that the app can create, with every
    /// kind of relationship a card can show.
    static let sampleDatabase = DiagramSample("sample database", [
        SampleTable("customers", ["id*", "name", "email!", "city", "created_at"]),
        SampleTable("addresses", ["id*", "customer_id", "street", "postal_code", "city", "country"], keys: [
            key("customer_id", to: "customers", onDelete: .cascade),
        ]),
        SampleTable("categories", ["id*", "parent_id?", "name!"], keys: [key("parent_id", to: "categories", onDelete: .setNull)]),
        SampleTable("suppliers", ["id*", "name!", "email", "country"]),
        SampleTable("products", ["id*", "name!", "category_id", "price"], keys: [key("category_id", to: "categories")]),
        SampleTable("product_suppliers", ["product_id*", "supplier_id*", "unit_cost", "lead_time_days"], keys: [
            key("product_id", to: "products", onDelete: .cascade), key("supplier_id", to: "suppliers", onDelete: .cascade),
        ]),
        SampleTable(
            "orders",
            ["id*", "customer_id", "shipping_address_id", "billing_address_id?", "status", "ordered_at"],
            keys: [
                key("customer_id", to: "customers"), key("shipping_address_id", to: "addresses"),
                key("billing_address_id", to: "addresses"),
            ]
        ),
        SampleTable(
            "order_items", ["id*", "order_id", "product_id", "quantity", "unit_price"],
            unique: [["order_id", "product_id"]],
            keys: [key("order_id", to: "orders", onDelete: .cascade), key("product_id", to: "products")]
        ),
        SampleTable("shipments", ["id*", "order_id", "tracking_code!", "shipped_at", "delivered_at?"], keys: [
            key("order_id", to: "orders", onDelete: .cascade),
        ]),
        SampleTable(
            "shipment_items", ["id*", "shipment_id", "order_id", "product_id", "quantity"],
            unique: [["shipment_id", "product_id"]],
            keys: [
                key("shipment_id", to: "shipments", onDelete: .cascade),
                key("order_id", "product_id", to: "order_items", ["order_id", "product_id"]),
            ]
        ),
        SampleTable("payments", ["id*", "order_id!", "method", "amount", "paid_at", "refunded_at?"], keys: [
            key("order_id", to: "orders", onDelete: .cascade),
        ]),
        SampleTable("reviews", ["id*", "product_id", "customer_id?", "rating", "body", "created_at"], keys: [
            key("product_id", to: "products", onDelete: .cascade),
            key("customer_id", to: "customers", onDelete: .setNull),
        ]),
    ])

    /// Thirty tables with a loop, a self-reference and tables that much
    /// refers to, as a schema that has grown for some years.
    static let shop = DiagramSample("shop of 30 tables", [
        table("countries", [], ["code!"]), table("regions", ["countries"]), table("customer_groups"),
        SampleTable("customers", ["id*", "group_id", "default_address_id?", "email!"], keys: [
            key("group_id", to: "customer_groups"), key("default_address_id", to: "addresses"),
        ]),
        table("addresses", ["customers", "regions"], ["street"]), table("brands"),
        SampleTable("categories", ["id*", "parent_id?"], keys: [key("parent_id", to: "categories")]),
        table("products", ["brands", "categories"], ["name"]), table("product_variants", ["products"], ["sku!"]),
        table("product_images", ["products"], ["url"]), table("suppliers", ["countries"]),
        table("product_suppliers", ["products", "suppliers"]), table("warehouses", ["regions"]),
        table("stock_levels", ["warehouses", "product_variants"], ["quantity"]), table("carts", ["customers"]),
        table("cart_items", ["carts", "product_variants"], ["quantity"]), table("carriers"),
        SampleTable("orders", ["id*", "customer_id", "shipping_id", "billing_id?", "placed_at"], keys: [
            key("customer_id", to: "customers"), key("shipping_id", to: "addresses"), key("billing_id", to: "addresses"),
        ]),
        table("order_items", ["orders", "product_variants"], ["quantity"]), table("payments", ["orders"], ["amount"]),
        table("refunds", ["payments"], ["amount"]), table("shipments", ["orders", "carriers", "warehouses"]),
        table("shipment_items", ["shipments", "order_items"]), table("coupons"), table("order_coupons", ["orders", "coupons"]),
        table("reviews", ["products", "customers"], ["rating"]), table("price_lists", ["customer_groups"]),
        table("price_list_items", ["price_lists", "product_variants"], ["price"]), table("tax_rates", ["regions"]),
        SampleTable("employees", ["id*", "manager_id?", "warehouse_id"], keys: [
            key("manager_id", to: "employees"), key("warehouse_id", to: "warehouses"),
        ]),
    ])

    /// Tables that mostly refer to one of a few before them, as real schemas
    /// do, and one key in twenty the other way round, for loops.
    static func generated(tables: Int, keys: Int, seed: UInt64) -> DiagramSample {
        var random = SeededRandom(seed: seed)
        var parents = [[Int]](repeating: [], count: tables)
        for index in 0..<keys {
            let child = index < tables - 1 ? index + 1 : 1 + random.number(below: tables - 1)
            let reach = random.number(below: 2) == 0 ? child : max(1, child / 6)
            let parent = random.number(below: reach)
            let (from, to) = index % 20 == 19 ? (parent, child) : (child, parent)
            if !parents[from].contains(to) { parents[from].append(to) }
        }
        return DiagramSample("generated \(tables) tables", parents.enumerated().map { index, parents in
            table("t\(padded(index, 3))", parents.map { "t\(padded($0, 3))" }, ["name"])
        })
    }

    /// A few tables with keys of one and two columns between any of them,
    /// for the cases nobody thought of. Tables may refer to themselves and to
    /// each other, and keys may share columns.
    static func random(seed: UInt64) -> DiagramSample {
        var random = SeededRandom(seed: seed)
        let count = 2 + random.number(below: 9)
        let columns = ["id*", "code!", "a_id", "b_id?", "c_id", "d_id?"]
        let names = columns.map { text in String(text.prefix { !"*!?".contains($0) }) }
        return DiagramSample("random \(seed)", (0..<count).map { index in
            SampleTable("t\(padded(index, 2))", columns, keys: (0..<random.number(below: 4)).map { _ in
                let parent = "t\(padded(random.number(below: count), 2))"
                let first = 2 + random.number(below: 4), second = 2 + random.number(below: 4)
                return first == second
                    ? key(names[first], to: parent, [names[random.number(below: 2)]])
                    : key(names[first], names[second], to: parent, ["id", "code"])
            })
        })
    }
}

private func padded(_ number: Int, _ length: Int) -> String {
    let digits = String(number)
    return String(repeating: "0", count: max(0, length - digits.count)) + digits
}

/// SplitMix64, so that every run draws the same values.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// For a sample with a pinned result. `Int.random(in:using:)` may draw
    /// other numbers from the same generator in another version of Swift
    /// (https://developer.apple.com/documentation/swift/int/random(in:using:)).
    mutating func number(below limit: Int) -> Int { Int(next() % UInt64(limit)) }
}
