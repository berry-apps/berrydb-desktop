extension RoutineGap {
    /// What an error of the server says about the routines or views that were
    /// asked for. For a document that names the reason beside each of them.
    ///
    /// Nil for one that ends the reading: the task was cancelled, the
    /// connection is gone, or the driver has no such question. The words of an
    /// error can hold names and values, so only its code is kept.
    ///
    /// Ask on the task that read, and only about a connection that nothing but
    /// the reading uses, as the one of `SessionCatalog.reading`: where a person
    /// can stop a statement by itself, `DriverError.cancelled` can be that stop.
    public static func reason(for error: any Error, driver: DriverID) -> RoutineGap? {
        guard !Task.isCancelled else { return nil }
        switch error {
        case DriverError.cancelled: return endsLateStatementsAsCancelled(driver) ? .notReadYet : nil
        case DriverError.queryFailed(_, let number, let fields): return reason(number: number, fields: fields, driver: driver)
        default: return nil
        }
    }

    /// The same for a page that a person reads and that nobody asks for again
    /// later, on a connection where the person can stop a statement. So a cancel
    /// has no reason, and a limit that is set on the server is an error with its
    /// code and not `notReadYet`.
    package static func lastingReason(for error: any Error, driver: DriverID) -> RoutineGap? {
        guard case DriverError.queryFailed(_, let number, let fields) = error, let gap = reason(for: error, driver: driver) else { return nil }
        return gap == .notReadYet ? failed(number: number, fields: fields) : gap
    }

    private static func failed(number: Int32?, fields: ServerErrorFields?) -> RoutineGap {
        .failed(code: number.map { String($0) } ?? fields?.code)
    }

    /// The same for the number of an error, which a server can also give as a
    /// value in a row.
    package static func reason(number: Int32?, fields: ServerErrorFields? = nil, driver: DriverID) -> RoutineGap {
        if isLock(number: number, fields: fields, driver: driver) { return .locked }
        if fields?.isRefusal == true { return .missingRight(nil) }
        // A limit that is set on the server: 57014 of PostgreSQL, 3024 of MySQL
        // and 1969 of MariaDB. On libSQL the one of the app for a request.
        if fields?.isStop == true { return .notReadYet }
        return failed(number: number, fields: fields)
    }

    /// Whether the driver reports a statement as cancelled that ran into the
    /// limit in time which the app gave it. PostgreSQL has one in each scope of
    /// catalog reads, and MySQL and MariaDB on each connection for metadata.
    ///
    /// The other engines have no such limit, so a cancel there is a stop. The
    /// waits for a lock that the app bounds end with an error of their own: 1222
    /// on SQL Server and SQLITE_BUSY on SQLite. A request that a libSQL server
    /// does not answer in five minutes ends with an error that `isStop`.
    private static func endsLateStatementsAsCancelled(_ driver: DriverID) -> Bool { driver == .postgres || driver == .mysql }

    /// Whether another session held what was asked for. On SQL Server 1222 is
    /// the end of the wait for a lock, and 601 says that rows moved while they
    /// were read without one
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/errors-events/database-engine-events-and-errors).
    /// 1205 is the end of a wait on MySQL and MariaDB
    /// (https://dev.mysql.com/doc/mysql-errors/8.4/en/server-error-reference.html),
    /// and 55P03 on PostgreSQL
    /// (https://www.postgresql.org/docs/current/errcodes-appendix.html).
    private static func isLock(number: Int32?, fields: ServerErrorFields?, driver: DriverID) -> Bool {
        switch driver {
        case .sqlserver: number == 1222 || number == 601
        case .mysql: number == 1205
        case .postgres: fields?.code == "55P03"
        case .sqlite, .libsql: fields?.isSQLiteLock == true
        default: false
        }
    }
}
