import BerryDriverKit
import Foundation

/// The names of the constraints and indexes of one table that the server
/// chose, each with what is left of it without the number, which is another
/// one in each database.
struct ServerNames: Sendable, Equatable {
    /// Of constraints and indexes.
    private(set) var constraints: [String: String] = [:]
    private(set) var foreignKeys: [String: String] = [:]

    init() {}

    init(_ rules: TableRules, of table: String, engine: SchemaSnapshot.Engine) {
        func stem(_ name: String, isForeignKey: Bool) -> String? {
            switch engine {
            case .sqlserver: Self.withoutHash(name, chosenByServer: rules.systemNames)
            case .mysql: Self.withoutNumber(name, of: table)
            case .mariadb: Self.withoutNumber(name, of: table) ?? (isForeignKey ? Self.ofANumber(name) : nil)
            case .postgres, .sqlite: nil
            }
        }
        for name in rules.constraints.compactMap(\.name) + rules.indexes.map(\.name) {
            constraints[name] = stem(name, isForeignKey: false)
        }
        for name in rules.foreignKeys.compactMap(\.name) { foreignKeys[name] = stem(name, isForeignKey: true) }
    }

    /// SQL Server ends `PK__orders__` with a hash of the object's id, and its
    /// catalog says which names it chose. A person can choose one that looks
    /// alike, so the form counts only where the catalog was not asked.
    private static func withoutHash(_ name: String, chosenByServer names: Set<String>?) -> String? {
        let short = name.replacingOccurrences(
            of: #"^((PK|UQ|DF|CK|FK)__.+?)_*[0-9A-F]{8,16}$"#, with: "$1", options: .regularExpression
        )
        if let names { return names.contains(name) ? short : nil }
        return short == name ? nil : short
    }

    /// MySQL and MariaDB count: `orders_ibfk_1`, `orders_chk_1` and, for a
    /// check of MariaDB, `CONSTRAINT_1`. Nothing says who chose a name. The
    /// table is left out, since it can have another name on the other side.
    private static func withoutNumber(_ name: String, of table: String) -> String? {
        for kind in ["ibfk", "chk"] where name.hasPrefix("\(table)_\(kind)_") {
            let number = name.dropFirst(table.count + kind.count + 2)
            if isNumber(number) { return kind }
        }
        guard name.hasPrefix("CONSTRAINT_"), isNumber(name.dropFirst(11)) else { return nil }
        return "CONSTRAINT"
    }

    /// From 12.1 on MariaDB calls a foreign key without a name `1`
    /// (`dict_table_get_foreign_id` in `storage/innobase/handler/ha_innodb.cc`
    /// of that branch); 12.0 still says `orders_ibfk_1`.
    private static func ofANumber(_ name: String) -> String? { isNumber(name[...]) ? "ibfk" : nil }

    private static func isNumber(_ text: Substring) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Without these names, for a text that is laid beside the one of the
    /// other side.
    func removed(from rules: TableRules) -> TableRules {
        var rules = rules
        rules.systemNames = nil
        for place in rules.constraints.indices where rules.constraints[place].name.map({ constraints[$0] != nil }) == true {
            rules.constraints[place].name = nil
        }
        for place in rules.indexes.indices where constraints[rules.indexes[place].name] != nil { rules.indexes[place].name = "" }
        for place in rules.foreignKeys.indices where rules.foreignKeys[place].name.map({ foreignKeys[$0] != nil }) == true {
            rules.foreignKeys[place].name = nil
        }
        return rules
    }

    /// The name an item is paired by, with a sign in front that no chosen one
    /// has.
    static func pairing(_ name: String?, _ made: [String: String]) -> String? {
        name.map { name in made[name].map { "\u{0}\($0)" } ?? name }
    }
}
