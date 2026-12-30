import BerryDriverKit

/// A result of the server has the name and type of each column and nothing
/// about the table behind it (`Col` in
/// https://github.com/tursodatabase/libsql/blob/main/docs/HRANA_3_SPEC.md), so
/// it is not asked.
extension LibSQLIntrospector: ViewColumnReading {
    func columns(ofView view: TableRef) async throws -> ViewColumns { ViewColumns(gap: .notGiven) }
}
