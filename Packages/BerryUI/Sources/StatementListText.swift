import BerryCore
import BerryDriverKit
import Foundation

/// What the Costly Statements tab says in words.
enum StatementListText {
    typealias Lookup = (String.LocalizationValue) -> String

    /// What is missing for the list, and what the owner of the server does
    /// about it.
    static func missing(
        _ missing: StatementSourceMissing, source: String, engine: DriverID, _ text: Lookup = { L($0) }
    ) -> (title: String, detail: String) {
        let database = missing.database
        switch missing.state {
        case .notLoaded:
            return (
                text("This server does not record what its statements cost."),
                text("The library \(source) is not loaded. The owner of the server adds it to shared_preload_libraries and restarts the server.")
            )
        case .notInstalled:
            return (
                text("The extension \(source) is not in the database “\(database)”."),
                text("The server has it loaded. An administrator runs this statement in the database to see what it recorded:")
            )
        case .off where engine == .mysql:
            return (
                text("The \(source) of this server is off."),
                text("It records what statements cost. The owner of the server sets performance_schema=ON in the server's configuration and restarts the server.")
            )
        case .off where engine == .postgres:
            return (
                text("\(source) is told to record nothing."),
                text("The owner of the server sets pg_stat_statements.track to top or all.")
            )
        case .off:
            return (
                text("The \(source) of the database “\(database)” is off."),
                text("It records what statements cost. An administrator turns it on with this statement:")
            )
        case .notGrouped:
            return (
                text("The \(source) of this server does not record statements by kind."),
                text("An administrator turns that on with this statement, until the server restarts:")
            )
        case .systemDatabase:
            return (
                text("The \(source) does not record the database “\(database)”."),
                text("SQL Server keeps one for each database of its users. Choose such a database for this connection.")
            )
        case .needsNewerServer:
            return (
                text("This server is too old for this list."),
                text("The \(source) comes with SQL Server 2016 and later.")
            )
        case .needsPrivilege, .recording, .paused:
            return (
                text("Your login may not read what the statements of this server cost."),
                // The statement names the login, which the server may not have said.
                missing.login == nil || missing.privilege == nil
                    ? text("It lacks \(missing.privilege ?? source). An administrator can grant it.")
                    : text("It lacks \(missing.privilege ?? source). An administrator can grant it with this statement:")
            )
        }
    }

    /// Nil for an error that the connection explains itself. What the server
    /// says about a statement can quote its values, which are somebody else's,
    /// so only the code of the error is shown.
    static func refusal(_ error: any Error, _ text: Lookup = { L($0) }) -> String? {
        switch error {
        case DriverError.queryFailed(_, let code, let fields):
            text("The server gave no plan for this statement (error \(Self.code(code, fields))). BerryDB leaves out its message, since it can quote values of the statement.")
        case StatementPlanRefused.lacksValues:
            text("The server lists this statement without its values, and it cannot plan it without them. Open it in a query tab, put values in and choose Explain there.")
        case StatementPlanRefused.cutOff:
            text("The server kept only the beginning of this statement, so it cannot plan it.")
        case StatementPlanRefused.noPlan:
            text("Only statements such as SELECT, INSERT, UPDATE and DELETE have a plan.")
        case StatementPlanRefused.notKept:
            text("The server no longer has a plan of this statement.")
        case StatementPlanRefused.notUnderstood:
            text("This plan is too large or has a form that BerryDB does not know. It can hold values from other people's statements, so it is not shown.")
        case SidePlanRefused.statement:
            text("This server plans such a statement only on a connection that can change data, so BerryDB does not ask for it here. Open it in a query tab and choose Explain there.")
        case SidePlanRefused.noConnection:
            text("No separate read-only connection to the database of this statement is available, so BerryDB does not ask for its plan.")
        default: nil
        }
    }

    /// What is asked before the plan of a statement that another login sent.
    static func question(_ text: Lookup = { L($0) }) -> (title: String, detail: String) {
        (
            text("Show the plan of a statement from another login?"),
            text("While PostgreSQL plans a statement, it can run functions that the statement uses, here with the rights of your login. BerryDB plans in a read-only transaction, but a function can get around that, for example through a connection of its own. Go on only if you trust them.")
        )
    }

    private static func code(_ number: Int32?, _ fields: ServerErrorFields?) -> String {
        if let number { return "\(number)" }
        return fields?.code ?? "?"
    }

    static func paused(_ source: String, isFull: Bool, _ text: Lookup = { L($0) }) -> String {
        let state = text("The \(source) is read-only now, so the latest runs are not in this list.")
        return isFull ? state + " " + text("It is full. An administrator can give it more space.") : state
    }

    static func title(of order: StatementOrder) -> String {
        switch order {
        case .total: L("Total Time")
        case .runs: L("Runs")
        case .average: L("Average Time")
        case .rows: L("Rows")
        }
    }

    static func time(_ seconds: Double) -> String { PlanNumberText.time(seconds * 1_000) }

    static func count(_ number: Double) -> String { number.formatted(.number.precision(.fractionLength(0))) }

    /// How much of the record is on show.
    static func summary(_ listing: StatementListing) -> String {
        let read = listing.statements.count
        guard listing.available > read else { return read == 1 ? L("1 statement") : L("\(read) statements") }
        return L("First \(read) of \(listing.available) statements, sorted by \(title(of: listing.request.order))")
    }

    /// The numbers of the statements the server did not keep apart, named as in
    /// the head of the table.
    static func remainder(_ remainder: StatementRemainder, _ text: Lookup = { L($0) }) -> String {
        var numbers: [(StatementOrder, String)] = [(.total, time(remainder.total)), (.runs, count(remainder.runs))]
        if let rows = remainder.rows { numbers.append((.rows, count(rows))) }
        let list = numbers.map { "\(title(of: $0.0)): \($0.1)" }.joined(separator: " · ")
        return text("Other statements, counted only as a total: \(list)")
    }

    /// Only MySQL and MariaDB have such statements. The setting is read when
    /// the server starts
    /// (https://dev.mysql.com/doc/refman/8.4/en/performance-schema-system-variables.html#sysvar_performance_schema_digests_size).
    static func remainderReason(_ text: Lookup = { L($0) }) -> String {
        text("The server's statistics are full, so it counts every new kind of statement together. The owner of the server sets a higher performance_schema_digests_size in the server's configuration and restarts the server.")
    }

    static func hidden(_ count: Int, _ text: Lookup = { L($0) }) -> String {
        count == 1 ? text("1 system statement hidden") : text("\(count) system statements hidden")
    }

    /// What is hidden and how much it cost, since a costly statement of another
    /// program can be among them. Short, for a narrow pane; `system` has the
    /// kinds.
    static func hiddenNote(_ count: Int, share: Double, _ text: Lookup = { L($0) }) -> String {
        let part = PlanNumberText.share(share)
        return text("\(hidden(count, text)), \(part) of the time of the statements read.")
    }

    /// Every kind of statement that `ListedStatementText.isSystem` knows.
    static func system(_ text: Lookup = { L($0) }) -> String {
        text("""
            These kinds are hidden, whoever sent them: reads of the server's own tables, SHOW, questions without a table such as \
            SELECT 1, changes of a setting, requests for a plan or for the columns of a query that do not run it, preparing a \
            statement, stopping another one, and steps of a transaction without work of their own. BerryDB sends such statements \
            in the background, and so do other programs.
            """)
    }

    /// Why the list is empty although the server answered with one.
    static func empty(hidden: Int, source: String, _ text: Lookup = { L($0) }) -> (title: String, detail: String) {
        hidden == 0
            ? (text("No statements recorded yet"), source) : (text("Only system statements so far"), Self.hidden(hidden, text))
    }

    static func since(_ date: Date) -> String {
        L("Counted since \(date.formatted(date: .abbreviated, time: .shortened))")
    }
}
