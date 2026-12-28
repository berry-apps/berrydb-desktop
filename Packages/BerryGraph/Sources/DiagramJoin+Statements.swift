import BerryCore
import BerryDiagram
import BerryDriverKit

extension DiagramJoin {
    /// Which of the statements have each join, as their places in the list, so
    /// that they can be named or, as for those of the history, counted. One of
    /// 100,000 bytes or more is left out: that is longer than anybody writes, a
    /// script with its rows. Not for the main thread.
    public static func places(in statements: [String], among names: TableNames, driver: DriverID) -> [DiagramJoin: [Int]] {
        var places: [DiagramJoin: [Int]] = [:]
        for (place, statement) in statements.enumerated() where statement.utf8.count < 100_000 && !Task.isCancelled {
            func side(_ side: StatementJoins.Side) -> Side { Side(table: side.table, column: side.column) }
            let joins = StatementJoins(in: statement, among: names, driver: driver).pairs.map { DiagramJoin(side($0.0), side($0.1)) }
            for join in Set(joins) { places[join, default: []].append(place) }
        }
        return places
    }
}
