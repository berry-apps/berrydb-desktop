import BerryCore
import BerryDriverKit
import BerryGraph
import Foundation

/// The words of the review of all accounts.
///
/// Each switch names every case, so that a new kind, subject or cause cannot
/// be shown with the words of another one.
enum AccessReviewText {
    // MARK: Rules

    static func title(_ kind: AccessRisk.Kind) -> String {
        switch kind {
        case .administrator: L("Administrators")
        case .canBecomeAdministrator: L("Can become an administrator")
        case .changesAccounts: L("Can change other accounts")
        case .reachesFiles: L("Can reach files of the server")
        case .runsPrograms: L("Can start programs on the server")
        case .openToEveryone: L("Open to every account")
        case .passesRowSecurity: L("Can get around row-level security")
        case .emptyPassword: L("Empty passwords")
        case .neverExpires: L("Passwords that never expire")
        case .orphaned: L("Users whose login is gone")
        }
    }

    /// Beside the title. Accounts of the provider are listed and not counted
    /// with those to look at, since nobody but the provider can change them.
    /// Every server has an administrator, who is no fault.
    static func count(_ found: AccessReviewSummary.Found, on product: AccessScope.Product) -> String {
        var parts: [String] = []
        if found.toLookAt > 0 {
            parts.append(found.kind == .administrator ? found.toLookAt.formatted() : L("\(found.toLookAt) to look at"))
        }
        if found.ofProvider > 0 { parts.append(L("\(found.ofProvider) managed by the provider")) }
        // The one sentence of these two rules that says more than the title.
        if found.kind == .neverExpires, case .postgres = product { parts.append(L("No end date is set")) }
        return parts.joined(separator: " · ")
    }

    // MARK: One finding

    /// Whether the sentence about each account says no more than the title of
    /// the group, so that it need not stand under every name.
    static func isSaidByTitle(_ kind: AccessRisk.Kind) -> Bool {
        switch kind {
        case .emptyPassword, .neverExpires: true
        case .administrator, .canBecomeAdministrator, .changesAccounts, .reachesFiles, .runsPrograms, .openToEveryone, .passesRowSecurity,
             .orphaned: false
        }
    }

    /// Whom it is about.
    static func account(_ risk: AccessRisk) -> String {
        guard risk.holder == .everyone else { return risk.account.text }
        // On SQL Server those come in as `guest`.
        if risk.account.name == "guest", risk.account.database != nil { return L("Every login without a user of its own (guest)") }
        return risk.account.name.isEmpty ? L("Every account") : L("Every account (\(risk.account.name))")
    }

    /// What else to know about the account. Nil for one that is like most.
    static func note(_ risk: AccessRisk, hasHiddenLogin: Bool = false) -> String? {
        var parts: [String] = []
        switch risk.holder {
        case .account: if hasHiddenLogin { parts.append(UserAccessText.hiddenLogin) }
        case .everyone: break
        // The role itself and those who first have to take it are entries of
        // their own, with the same name.
        case .role(let members):
            parts.append(
                risk.isActive ? L("Role, accounts in it that can do this at once: \(members)")
                    : L("Role, accounts in it that cannot do this at once: \(members)")
            )
        case .unlisted: parts.append(L("In no list of accounts that was read"))
        }
        if let database = risk.account.database { parts.append(L("In the database “\(database)”")) }
        if risk.isProviders { parts.append(L("Managed by the provider")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What the account can do, and by which way it comes to it.
    static func sentence(_ risk: AccessRisk, scope: AccessScope) -> String {
        var clauses = [power(risk, scope: scope)]
        if !risk.path.isEmpty { clauses.append(L("through \(UserAccessText.path(risk.path))")) }
        // What is open to everybody names its privilege first.
        if risk.kind != .openToEveryone, let privilege = risk.privilege {
            let place = risk.object.flatMap { Self.place($0, reach: risk.reach) }
            if risk.isOwned {
                clauses.append(place.map { L("as the owner of \($0)") } ?? L("as its owner"))
            } else {
                clauses.append(place.map { L("with \(privilege) on \($0)") } ?? L("with \(privilege)"))
            }
        } else if risk.privilege == nil, let object = risk.object, object.level == .database, let database = object.database {
            clauses.append(L("by code in the database “\(database)”"))
        }
        var sentences = [clauses.joined(separator: ", ") + "."]
        if risk.needsExternalScripts {
            sentences.append(L("Only where external scripts are enabled. BerryDB did not read that setting."))
        }
        if !risk.isActive { sentences.append(notAtOnce(risk, scope: scope)) }
        if risk.isSwitchedOff {
            sentences.append(L("The settings of the server keep it from working now. Whoever may change them can switch it on."))
        }
        if risk.kind == .reachesFiles, risk.privilege == "FILE" {
            sentences.append(L("The setting secure_file_priv can limit this. BerryDB did not read it."))
        }
        return sentences.joined(separator: " ")
    }

    /// On PostgreSQL the role can also be one that the account may still grant
    /// to itself.
    private static func notAtOnce(_ risk: AccessRisk, scope: AccessScope) -> String {
        let isAboutMembers = if case .role = risk.holder { true } else { false }
        return switch scope.product {
        case .postgres:
            isAboutMembers ? L("Not at once: these accounts first have to take a role, with SET ROLE or GRANT.")
                : L("Not at once: the account first has to take a role, with SET ROLE or GRANT.")
        case .mysql, .mariadb, .sqlServer, .azureSQLDatabase:
            isAboutMembers ? L("Not at once: these accounts first have to take a role, with SET ROLE.")
                : L("Not at once: the account first has to take a role, with SET ROLE.")
        }
    }

    private static func power(_ risk: AccessRisk, scope: AccessScope) -> String {
        let database = risk.reach.level == .server ? nil : risk.reach.database
        return switch risk.kind {
        case .administrator: database.map { L("Has every right in the database “\($0)”") } ?? L("Has every right on the server")
        case .canBecomeAdministrator:
            database.map { L("Can become an administrator of the database “\($0)”") } ?? L("Can become an administrator of the server")
        case .changesAccounts:
            changesOnlySome(risk, scope: scope) ? L("Can create accounts, and change those that it administers") : L("Can change other accounts")
        case .reachesFiles: L("Can reach files on the computer of the server")
        case .runsPrograms: L("Can start programs on the computer of the server")
        case .openToEveryone: opened(risk, scope: scope)
        case .passesRowSecurity: passing(scope)
        case .emptyPassword: L("Has an empty password")
        case .neverExpires: neverExpiring(scope)
        case .orphaned: L("Is still a user of the database, but its login is gone")
        }
    }

    /// From version 16 on it takes the ADMIN option on each account
    /// (https://www.postgresql.org/docs/16/role-attributes.html).
    private static func changesOnlySome(_ risk: AccessRisk, scope: AccessScope) -> Bool {
        guard case .postgres(let version) = scope.product else { return false }
        return version >= 160_000 && risk.privilege == "CREATEROLE"
    }

    /// A policy of SQL Server holds for everybody, an administrator as well,
    /// until somebody changes it
    /// (https://learn.microsoft.com/en-us/sql/relational-databases/security/row-level-security#permissions).
    private static func passing(_ scope: AccessScope) -> String {
        switch scope.product {
        case .sqlServer, .azureSQLDatabase: L("Can switch off the rules for single rows")
        case .postgres, .mysql, .mariadb: L("Rules for single rows do not hold it")
        }
    }

    /// PostgreSQL gives the same answer for a role without a password.
    private static func neverExpiring(_ scope: AccessScope) -> String {
        if case .postgres = scope.product { L("No end date is set for its password") } else { L("Has a password that never expires") }
    }

    private static func opened(_ risk: AccessRisk, scope: AccessScope) -> String {
        guard let privilege = risk.privilege else {
            // What `guest` of SQL Server is in, or an account without a name.
            if let role = risk.object { return L("Is in \(UserAccessText.place(role)), and has what that role has") }
            let host = risk.account.host ?? ""
            return host.isEmpty || host == "%" ? L("Lets anybody sign in with a name that has no account")
                : L("Lets anybody sign in from “\(host)” with a name that has no account")
        }
        let object = risk.object ?? .server
        // PostgreSQL has no such privilege on a schema or a database itself.
        if case .postgres = scope.product, object.level == .schema || object.level == .database,
           privilege.components(separatedBy: ", ").contains(where: { !AccessVerb.verbs(of: $0).isEmpty }) {
            return L("Gets \(privilege) on tables that are made later in \(UserAccessText.place(object))")
        }
        return L("Has \(privilege) on \(place(object, counted: risk.counted))")
    }

    /// With how many there are where the server counted them. A single table is
    /// named.
    private static func place(_ object: AccessObject, counted: AccessRisk.Counted?) -> String {
        guard let counted else { return UserAccessText.place(object) }
        let isColumn = object.level == .column
        if counted.count == 1, !isColumn, let example = counted.example {
            var single = object
            single.name = example
            return UserAccessText.place(single)
        }
        let place = UserAccessText.place(object)
        guard let example = counted.example else { return "\(place): \(counted.count)" }
        return isColumn ? L("\(place): \(counted.count), for example in “\(example)”") : L("\(place): \(counted.count), for example “\(example)”")
    }

    /// Nil where the sentence has said it.
    private static func place(_ object: AccessObject, reach: AccessObject) -> String? {
        switch object.level {
        case .server where object.name == nil: nil
        case .database where object.database == reach.database: nil
        case .server, .database, .schema, .table, .column, .routine, .principal: UserAccessText.place(object)
        }
    }

    /// Why the account has a power that its privilege or its role does not say
    /// by its name.
    static func why(_ reason: AccessRisk.Reason) -> String { L(String.LocalizationValue(reason.rawValue)) }

    // MARK: What was not looked at

    /// Said above everything, since each rule then looked at some accounts
    /// only. Nil when every account was listed, as PostgreSQL always does. What
    /// is missing there is what a role leads to, which has a line of its own.
    static func hidden(_ review: AccessReview) -> String? {
        if case .postgres = review.listing.scope.product { return nil }
        guard let gap = review.held.gaps.first(where: { $0.subject == .accounts && $0.cause != .reason(.engineHasNone) }) else { return nil }
        let count = accounts(review)
        if case .reason(.missingRight(let right)) = gap.cause {
            return L("This account lacks \(right), so it does not see every account or role. Accounts in this review: \(count).")
        }
        return L("Not every account is in this review: \(count).") + " " + reason(gap.cause)
    }

    private static func accounts(_ review: AccessReview) -> Int { review.listing.accounts.count { $0.kind != .role } }

    static func title(_ subject: AccessGap.Subject) -> String {
        switch subject {
        // Only on PostgreSQL. Elsewhere `hidden` says it.
        case .accounts: L("Which roles an account can give itself")
        case .signIn: L("How accounts sign in")
        case .grants: L("Privileges on the server, on databases and on schemas")
        case .tables: L("Privileges on tables and routines")
        case .programs: L("Privileges to start programs")
        case .files: L("Functions that open files of the server")
        case .parameters: L("The right to change settings of the server")
        case .trustedDatabases: L("Databases whose code the server trusts")
        case .laterGrants: L("Privileges on tables that are made later")
        case .database, .otherDatabases: L("Other databases")
        case .signInRules: L("Rules for signing in outside the database")
        case .otherKinds: L("Kinds of objects that this review never reads")
        }
    }

    /// A whole sentence. The words of `FindingWords` are taken where they do
    /// not speak of a count.
    static func reason(_ cause: AccessGap.Cause) -> String {
        switch cause {
        case .reason(let reason): sentence(self.reason(reason))
        case .beyond(let rows): L("There are more than \(rows.formatted()) rows, and the rest was not read.")
        case .notChosen: L("It is read only when it is chosen.")
        case .notRead: L("BerryDB does not read this.")
        case .keptIn(let database): L("The server keeps this in the database “\(database)”, which was not read.")
        }
    }

    private static func reason(_ reason: Evidence.Reason) -> String {
        switch reason {
        case .tookTooLong: L("The server took too long to answer")
        case .stopped: L("The reading was stopped")
        case .notGiven: L("The server does not tell this")
        case .missingRight(let right): L("This account lacks \(right)")
        case .failed, .engineHasNone, .stoppedByServer, .connectionLost, .serverError, .unknown: FindingWords.reason(reason)
        // Only a count can end so.
        case .onlyWhenAsked, .readsWholeTable, .runsView, .viewHoldsNoRows, .noStatistics, .serverDoesNotCount, .cannotCompare, .overLimit,
             .rowsNotChecked, .rowsCheckedInPart, .tableChanged:
            L("It was not read")
        }
    }

    private static func sentence(_ words: String) -> String { words.hasSuffix(".") ? words : words + "." }

    /// What a rule came to that found nothing. It says no more than what was
    /// looked at.
    static func text(_ outcome: AccessReview.Outcome) -> String {
        switch outcome {
        case .found(let count): L("\(count) to look at")
        case .nothingFound: L("Nothing found among all accounts.")
        case .nothingFoundIn(let database): L("Nothing found in the database “\(database)”. Other databases were not checked.")
        case .nothingFoundAmong(let count, let missing, let database):
            [
                missing.map { L("Not checked for all accounts, because this account lacks \($0).") } ?? L("Not checked for all accounts."),
                L("Nothing found among those that were read: \(count)."),
                database.map { L("Only the database “\($0)” was read.") },
            ].compactMap(\.self).joined(separator: " ")
        case .notChecked(.notRead): L("Not checked: what this needs was not read.")
        case .notChecked(let cause): notChecked(cause)
        case .engineHasNone: L("Does not exist on this server.")
        }
    }

    /// Above the names of the rules that came to `outcome` without looking at
    /// everything. As a title of their own the names read like findings.
    static func title(ofRulesWith outcome: AccessReview.Outcome) -> String {
        switch outcome {
        case .nothingFoundAmong(_, let missing?, _): L("Missing right: \(missing)")
        case .nothingFoundAmong: L("Only some accounts")
        case .found, .nothingFound, .nothingFoundIn, .notChecked, .engineHasNone: L("Rules that could not be checked")
        }
    }

    static func notChecked(_ cause: AccessGap.Cause) -> String { L("Not checked") + ". " + reason(cause) }

    static func names(_ kinds: [AccessRisk.Kind]) -> String { kinds.map(title).joined(separator: ", ") }

    /// The first of the names, and how many more there are.
    /// - Parameter hidden: why the server may have left some out.
    static func otherDatabases(_ names: [String], hidden: AccessGap.Cause?, canChoose: Bool) -> String {
        let most = 5, rest = names.count - most
        let list = names.prefix(most).joined(separator: ", ") + (rest > 0 ? ", " + L("and \(rest) others") : "")
        let text = sentence(L("Not checked: \(list)")) + (hidden.map { " " + L("There can be more.") + " " + reason($0) } ?? "")
        return canChoose ? text : text + " " + L("Open one of them in BerryDB to review it.")
    }

    /// How somebody gets in is decided by more than the accounts. Nil where the
    /// accounts themselves say from where, by their host.
    static func signInRules(_ product: AccessScope.Product) -> String? {
        switch product {
        case .postgres: L("Not checked: the rules of pg_hba.conf, which say who may sign in from where.")
        case .mysql, .mariadb: nil
        case .sqlServer, .azureSQLDatabase: L("Not checked: who is in the groups of Windows and Entra ID that can sign in.")
        }
    }

    /// Kinds of objects that no reading of this review covers. The sentence
    /// of the other two lists names things that it does read. What code does
    /// with the rights of another account comes first: somebody who may run it
    /// can do as much
    /// (https://www.postgresql.org/docs/current/sql-createfunction.html,
    /// https://learn.microsoft.com/en-us/sql/t-sql/statements/execute-as-clause-transact-sql).
    /// What certificates and keys of SQL Server hold goes to the code that they
    /// sign, and is left out with them
    /// (https://learn.microsoft.com/en-us/sql/t-sql/statements/add-signature-transact-sql).
    static func neverRead(_ product: AccessScope.Product) -> String {
        switch product {
        case .postgres:
            L("Not checked: what functions do with the rights of their owner, large objects, types, foreign servers, default privileges for functions, CREATE on pg_catalog, information_schema, and other kinds of objects.")
        case .mysql: L("Not checked: what views and routines read with the rights of their definer.")
        case .mariadb: L("Not checked: what views and routines read with the rights of their definer, and denials on single tables, columns and routines.")
        case .sqlServer, .azureSQLDatabase:
            L("Not checked: what procedures and functions do with EXECUTE AS, endpoints, types, assemblies, certificates and keys with what they hold, objects of the system, what every account holds on objects that come with the server, and other kinds of objects.")
        }
    }

    // MARK: The reading

    static func heading(_ connection: String) -> String { L("Review of privileges on \(connection)") }

    /// Said of every review, also of one that found nothing.
    static func limits(_ product: AccessScope.Product) -> String {
        switch product {
        case .postgres, .mysql, .mariadb: L("This review looks for known risky privileges, not for every one.")
        case .sqlServer, .azureSQLDatabase:
            L("This review looks for known risky privileges, not for every one, and does not subtract a DENY.")
        }
    }

    static var denied: String { L("A DENY exists for this privilege. It is not subtracted here.") }

    /// Where no rule found anything.
    static func nothing(_ review: AccessReview) -> String {
        hidden(review) == nil ? L("Nothing found in what was read. What was not checked is listed below.")
            : L("Too little could be read to say anything about this server.")
    }

    /// How much was read and what came of it, before anybody scrolls, and for
    /// which account.
    static func sum(_ summary: AccessReviewSummary) -> String {
        let review = summary.review
        let numbers = [accounts(review), summary.toLookAt, summary.unchecked.count].map { $0.formatted() }
        return L("Accounts: \(numbers[0]) · To look at: \(numbers[1]) · Not checked: \(numbers[2])") + " · "
            + L("Read with the account \(review.listing.scope.reader.text)")
    }

    /// What a press on the button sends, before anybody presses it.
    static var about: [ProductionCheckText.Line] {
        about(kept: L("What it reads stays in memory until the connection closes or, on PostgreSQL and SQL Server, another database is opened. Nothing of it is saved."))
    }

    /// - Parameter kept: how long the result stays, and what is saved of it.
    static func about(kept: String) -> [ProductionCheckText.Line] {
        [
            ProductionCheckText.Line(
                label: L("What is read"),
                text: L("The accounts of the server, their roles and privileges, and how they sign in. No rows, no passwords and no hashes of them.")
            ),
            ProductionCheckText.Line(
                label: L("How it connects"),
                text: L("It uses a connection of its own. BerryDB sends statements that read the catalog, and statements such as SET that apply only to that connection.")
            ),
            ProductionCheckText.Line(
                label: L("Load on the database"),
                text: L("The more accounts and privileges there are, the longer it takes. BerryDB stops after about two minutes and keeps what it has by then.")
            ),
            ProductionCheckText.Line(label: L("What is kept"), text: kept),
        ]
    }

    // MARK: Copy and save

    /// The review as a record. Which connection it is of comes first, and then
    /// what was not checked, so that the rest is not taken for the whole.
    /// - Parameter connection: its name in BerryDB. The address of the server
    ///   does not belong in a file that others get.
    static func csv(_ summary: AccessReviewSummary, of connection: String) -> String {
        let review = summary.review, scope = review.listing.scope
        let notes = [hidden(review), limits(scope.product)].compactMap(\.self)
        var rows = [[L("Connection"), scope.reader.text, connection, L("Read with this account")]]
        rows += notes.map { [L("Not checked"), "", $0, ""] }
        rows += summary.unchecked.map { [$0.title, "", $0.text, ""] }
        for found in summary.found {
            rows += found.risks.map { risk in
                let notes = [
                    note(risk, hasHiddenLogin: summary.hasHiddenLogin(risk)), risk.why(in: scope).map { why($0.reason) },
                    summary.isDenied(risk) ? denied : nil,
                ].compactMap(\.self)
                return [title(found.kind), account(risk), sentence(risk, scope: scope), notes.joined(separator: " · ")]
            }
        }
        rows += summary.nothingFound.map { [title($0.kind), "", $0.text, ""] }
        rows += summary.absent.map { [title($0), "", L("Does not apply to this server."), ""] }
        return UserAccessText.csv([L("Rule"), L("User"), L("Result"), L("Note")], rows, scope, review.readAt)
    }
}
