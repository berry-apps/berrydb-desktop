import BerryCore
import BerryDriverKit

/// The words about logins and their users in databases.
enum LoginText {
    typealias Line = AccessChangeText.Line

    /// Why it is not known whether the login has a user in a database, nil
    /// where it is known or still being asked.
    static func unchecked(_ row: LoginDatabasesModel.Row) -> String? {
        switch row.database.obstacle {
        case .closed?: return L("Not checked: this connection's account cannot open it.")
        case .notOnline(let state)?: return L("Not checked: it is not online (\(state)).")
        case nil: break
        }
        switch row.content {
        case .failed(let message): return L("Not checked: \(message)")
        case .read(let content) where content.user == nil:
            return content.missingPrivilege.map { L("Not certain: without \($0) the server hides its users.") }
        case .none, .running, .read: return nil
        }
    }

    /// Below the name of a database the login comes into.
    static func user(_ row: LoginDatabasesModel.Row) -> String {
        guard let user = row.user, !user.isOwner else { return L("Owner of the database") }
        return L("As “\(user.name)”") + " · " + roles(Set(user.roles))
    }

    static func roles(_ roles: Set<String>) -> String {
        roles.isEmpty ? L("No role") : roles.sorted().joined(separator: ", ")
    }

    // MARK: What came of the statements

    static func created(_ login: AccountName, _ outcome: LoginPlan.Outcome) -> [Line] {
        guard !outcome.isComplete else { return [Line(L("The login “\(login.text)” was created."), .good)] }
        let line = Line(L("The login “\(login.text)” was created and can sign in, but not every database was opened to it."), .warning)
        return [line] + changed(outcome)
    }

    static func changed(_ outcome: LoginPlan.Outcome) -> [Line] {
        var lines: [Line] = []
        let done = databases(outcome)
        if !done.isEmpty { lines.append(Line(L("Done in: \(done.joined(separator: ", "))"), .good)) }
        lines += outcome.failures.map { failure in
            let reason = writeFailureMessage(failure.error)
            return failure.mayBeDone ? unanswered(failure.database, reason)
                : Line(L("Nothing was changed in “\(failure.database)”: \(reason)"), .stop)
        }
        return lines + notSent(outcome)
    }

    static func dropped(_ login: AccountName, _ outcome: LoginPlan.Outcome) -> [Line] {
        var lines = [Line(L("The login “\(login.text)” was dropped."), .good)]
        let done = databases(outcome)
        if !done.isEmpty { lines.append(Line(L("Its user was dropped in: \(done.joined(separator: ", "))"), .good)) }
        lines += outcome.failures.map { failure in
            let reason = writeFailureMessage(failure.error)
            return failure.mayBeDone ? unanswered(failure.database, reason)
                : Line(L("Its user is still in “\(failure.database)”, now without a login: \(reason)"), .warning)
        }
        return lines + notSent(outcome)
    }

    /// About the login itself, made or dropped.
    static func unanswered(_ reason: String) -> Line {
        Line(L("No answer came, so the login may have been changed. Read the list of accounts again before you repeat it: \(reason)"), .warning)
    }

    private static func databases(_ outcome: LoginPlan.Outcome) -> [String] {
        outcome.done.compactMap { subject in
            guard case .database(let name) = subject else { return nil }
            return name
        }
    }

    private static func unanswered(_ database: String, _ reason: String) -> Line {
        Line(L("No answer came from “\(database)”, so it may have been changed: \(reason)"), .warning)
    }

    private static func notSent(_ outcome: LoginPlan.Outcome) -> [Line] {
        guard !outcome.notSent.isEmpty else { return [] }
        let names = outcome.notSent.joined(separator: ", ")
        return [Line(L("Not tried, because the connection was lost: \(names)"), .warning)]
    }
}
