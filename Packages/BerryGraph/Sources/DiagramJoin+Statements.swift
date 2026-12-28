import BerryCore
import BerryDiagram
import BerryDriverKit

extension DiagramJoin {
    /// How many of the statements have each join. A statement counts once,
    /// however often it was run. Not for the main thread.
    public static func counts(in statements: [String], among names: TableNames, driver: DriverID) -> [DiagramJoin: Int] {
        var counts: [DiagramJoin: Int] = [:]
        // Longer than anybody writes: a script with its rows.
        for statement in Set(statements) where statement.utf8.count < 100_000 && !Task.isCancelled {
            func side(_ side: StatementJoins.Side) -> Side { Side(table: side.table, column: side.column) }
            let joins = StatementJoins(in: statement, among: names, driver: driver).pairs.map { DiagramJoin(side($0.0), side($0.1)) }
            for join in Set(joins) { counts[join, default: 0] += 1 }
        }
        return counts
    }
}
