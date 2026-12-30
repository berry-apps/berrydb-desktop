import BerryCore
import BerryDiagram
import BerryDriverKit

extension DiagramJoin {
    /// The length in bytes from which `places` leaves a statement out: only a
    /// script with its rows is that long.
    static let tooManyBytes = 100_000

    /// Which of the statements have each join, as their places in the list, so
    /// that they can be named or, as for those of the history, counted. Each
    /// join is there alone, and those that one condition has together
    /// (`StatementJoins.together`) are there as a whole too. A statement of
    /// 100,000 bytes or more is left out: that is longer than anybody writes, a
    /// script with its rows. Not for the main thread.
    public static func places(in statements: [String], among names: TableNames, driver: DriverID) -> [Set<DiagramJoin>: [Int]] {
        var places: [Set<DiagramJoin>: [Int]] = [:]
        for (place, statement) in statements.enumerated() where statement.utf8.count < tooManyBytes && !Task.isCancelled {
            func side(_ side: StatementJoins.Side) -> Side { Side(table: side.table, column: side.column) }
            func joins(_ pairs: [(StatementJoins.Side, StatementJoins.Side)]) -> Set<DiagramJoin> {
                Set(pairs.map { DiagramJoin(side($0.0), side($0.1)) })
            }
            let read = StatementJoins(in: statement, among: names, driver: driver)
            for joined in Set(joins(read.pairs).map { Set([$0]) } + read.together.map(joins)) { places[joined, default: []].append(place) }
        }
        return places
    }
}

extension SchemaSnapshot {
    /// The views that join columns of tables, by name and in order. The joins
    /// are as in `DiagramJoin.places`. A name without its schema that several
    /// tables or views have is left out, since the text of a view does not say
    /// which one it means. Not for the main thread.
    public var joinsOfViews: [Set<DiagramJoin>: [String]] {
        // The views stand among the tables, so that a name both have is no
        // table's alone, and what is joined with a view is taken out below.
        var named: [SchemaObject] = [], isView: Set<DiagramNodeID> = [], views: [(name: String, text: String)] = []
        for object in objects {
            let key = object.key
            named.append(SchemaObject(kind: .table, name: key.name, database: key.database))
            guard key.kind != SchemaObjectKind.table.rawValue else { continue }
            isView.insert(DiagramNodeID(TableRef(database: key.database, name: key.name)))
            if let text = object.rules?.viewText {
                views.append((name: [key.database, key.name].compactMap(\.self).joined(separator: "."), text: text))
            }
        }
        views.sort { $0.name < $1.name }
        let places = DiagramJoin.places(
            in: views.map(\.text), among: TableNames(named, defaultSchema: nil), driver: engine.driver
        ).filter { joined, _ in joined.allSatisfy { !isView.contains($0.first.table) && !isView.contains($0.second.table) } }
        return places.mapValues { $0.map { views[$0].name } }
    }
}
