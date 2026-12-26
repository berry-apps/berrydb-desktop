import BerryCore
import BerryDriverKit
import Foundation

/// The words of the access views.
enum UserAccessText {
    static func message(for error: any Error) -> String {
        guard let refused = error as? AccessReadRefused else { return error.localizedDescription }
        guard let reader = refused.reader else {
            return L("The server does not let this account read users and privileges. It needs \(refused.privilege).")
        }
        return L("The server does not let “\(reader)” read users and privileges. It needs \(refused.privilege).")
    }

    /// Said above a list that can be shorter than the truth.
    static func incomplete(_ scope: AccessScope) -> String? {
        scope.missingPrivilege.map {
            L("“\(scope.reader.text)” does not hold \($0), so the server hides some users and privileges. What is shown can be incomplete.")
        }
    }

    static func coverage(_ scope: AccessScope) -> String? {
        scope.database.map { L("Objects of the database “\($0)” only") }
    }

    /// What the reading does not cover and can matter for an audit.
    static func notIncluded(_ product: AccessScope.Product) -> String {
        switch product {
        case .postgres:
            L("Not included: default privileges for future tables, row-level security, large objects, foreign servers and the system schemas.")
        case .mysql, .mariadb:
            L("Not included: PROXY grants, and what views and routines read with the rights of their definer.")
        case .sqlServer, .azureSQLDatabase:
            L("Not included: access through Windows and Entra groups, row-level security, and permissions on endpoints, types, assemblies, certificates and keys.")
        }
    }

    static var emptyHost: String {
        L("Its host is empty, which the server may take for the account of this name at every host. It is not changed or dropped here, so that no other account is.")
    }

    /// Why an account cannot be dropped here, nil when it can. MySQL and
    /// MariaDB drop the account that asks for it without a word, and the next
    /// sign-in fails.
    static func dropRefusal(_ account: AccountInfo, in listing: AccountListing? = nil) -> String? {
        if account.isPermanent { return L("The server keeps this account.") }
        if account.hasEmptyHost { return emptyHost }
        if listing?.isOwn(account) == true { return L("You are signed in with this account.") }
        return account.name.database.map { L("It exists only in the database “\($0)”.") }
    }

    /// Why an account has no password that can be changed here, nil when it
    /// has one.
    static func passwordRefusal(_ account: AccountInfo) -> String? {
        switch account.kind {
        case .password: account.hasEmptyHost ? emptyHost : nil
        case .windowsUser, .windowsGroup: L("Windows keeps its password.")
        case .entraUser, .entraGroup: L("Microsoft Entra ID keeps its password.")
        case .external(let method): L("It signs in with \(method), not with a password kept on this server.")
        case .role: L("A role that cannot sign in needs no password.")
        case .databaseUser: L("It has no login, so it has no password.")
        }
    }

    /// Why the access of an account cannot be changed here, nil when it can.
    static func accessRefusal(_ account: AccountInfo) -> String? {
        if account.hasEmptyHost { return emptyHost }
        return account.kind == .role ? L("What a role may do reaches everybody in it. Only users are changed here.") : nil
    }

    /// The predefined roles of PostgreSQL that lead out of the database
    /// (https://www.postgresql.org/docs/current/predefined-roles.html).
    static func risk(of role: AccountName, scope: AccessScope) -> String? {
        let roles = ["pg_execute_server_program", "pg_read_server_files", "pg_write_server_files"]
        guard case .postgres = scope.product, roles.contains(role.name) else { return nil }
        return L("Reaches the files or programs of the server, which can be used to become a superuser.")
    }

    /// An account that can sign in and has members is both.
    static func kind(_ access: AccountAccess) -> String {
        let kind = Self.kind(access.account)
        return access.account.kind == .role || access.members.isEmpty ? kind : kind + " · " + L("Also a role for others")
    }

    static func kind(_ account: AccountInfo) -> String {
        switch account.kind {
        case .password: L("Password")
        case .windowsUser: L("Windows user")
        case .windowsGroup: L("Windows group")
        case .entraUser: L("Entra ID user")
        case .entraGroup: L("Entra ID group")
        case .external(let method): L("Signs in with \(method)")
        case .role: L("Role")
        case .databaseUser(orphaned: true): L("Orphaned: its login is gone")
        case .databaseUser(orphaned: false): L("User without a login")
        }
    }

    /// The line below the name in the list.
    static func summary(_ account: AccountInfo) -> String {
        var parts = [kind(account)]
        if account.isAdministrator { parts.append(L("Superuser")) }
        switch account.kind {
        case .role, .databaseUser: break
        default: if !account.canSignIn { parts.append(L("Cannot sign in")) }
        }
        return parts.joined(separator: " · ")
    }

    static func path(_ names: [AccountName]) -> String {
        names.map(\.text).joined(separator: " → ")
    }

    static func administrator(_ access: AdministratorAccess) -> String {
        switch access {
        case .itself:
            L("Superuser or server administrator. It can do everything on this server, whatever is listed below.")
        case .through(let path):
            L("Server administrator through \(Self.path(path)). It can do everything on this server, whatever is listed below.")
        case .possible(let path):
            L("Can become a superuser with SET ROLE, through \(Self.path(path)). The list below does not include that.")
        }
    }

    static func source(_ entry: AccessEntry) -> String {
        var text: String
        let roles = entry.roles
        switch entry.grant.kind {
        case .owned: text = roles.isEmpty ? L("As its owner") : L("Its owner is the role \(path(roles))")
        case .granted, .denied:
            if entry.isEveryone {
                text = L("Open to every account (\(entry.grant.holder.name))")
            } else {
                text = roles.isEmpty ? L("Direct") : L("Through the role \(path(roles))")
            }
        }
        if !entry.isActive { text += " · " + L("only after SET ROLE") }
        if let grantor = entry.grant.grantor { text += " · " + L("granted by “\(grantor.text)”") }
        if entry.grant.isGrantable, entry.grant.kind == .granted { text += " · " + L("may pass it on") }
        return text
    }

    static func privileges(_ entry: AccessEntry) -> String {
        let words = entry.grant.privileges.joined(separator: ", ")
        switch entry.grant.kind {
        case .owned: return L("All rights")
        case .granted: return words
        case .denied: return L("Denied: \(words)")
        }
    }

    static func effective(_ access: ObjectAccess) -> String {
        if access.hasEveryRight { return L("All rights") }
        return access.effective.isEmpty ? L("No access") : access.effective.joined(separator: ", ")
    }

    /// Rights that reach an object from what contains it.
    static func fromAbove(_ entry: AccessEntry) -> String {
        L("\(entry.grant.privileges.joined(separator: ", ")) held on \(place(entry.grant.object))") + " – " + source(entry)
    }

    static func place(_ object: AccessObject) -> String {
        switch object.level {
        case .server: L("the whole server")
        case .database: L("the database “\(name(object))”")
        case .schema: L("the schema “\(name(object))”")
        case .table, .column, .routine, .principal: L("the table “\(name(object))”")
        }
    }

    static func gate(_ gate: AccessGate) -> String {
        L("Out of reach: \(gate.privilege) is missing on \(name(gate.object))")
    }

    static func level(_ level: AccessObject.Level) -> String {
        switch level {
        case .server: L("Server")
        case .database: L("Database")
        case .schema: L("Schema")
        case .table: L("Table or view")
        case .column: L("Column")
        case .routine: L("Routine")
        case .principal: L("Account")
        }
    }

    /// Without the database where the scope already names it.
    static func name(_ object: AccessObject) -> String {
        switch object.level {
        case .server: return L("Whole server")
        case .database: return object.database ?? ""
        case .schema: return object.schema ?? ""
        case .principal: return object.name ?? ""
        case .table, .column, .routine:
            let table = [object.schema ?? object.database, object.name].compactMap { $0 }.joined(separator: ".")
            guard let column = object.column else { return table }
            return object.level == .routine ? table + column : "\(table) (\(column))"
        }
    }

    static func verbs(_ access: TableAccess) -> String {
        if access.verbs.isEmpty, access.columnVerbs.isEmpty { return L("No access") }
        var parts: [String] = []
        if !access.verbs.isEmpty { parts.append(list(access.verbs)) }
        if !access.deniedColumnVerbs.isEmpty { parts.append(L("except some columns: \(list(access.deniedColumnVerbs))")) }
        if !access.columnVerbs.isEmpty { parts.append(L("on some columns: \(list(access.columnVerbs))")) }
        return parts.joined(separator: " · ")
    }

    static func list(_ verbs: Set<AccessVerb>) -> String {
        verbs.sorted().map { verb in
            switch verb {
            case .read: L("read")
            case .insert: L("add rows")
            case .update: L("change rows")
            case .delete: L("delete rows")
            }
        }.joined(separator: ", ")
    }

    // MARK: Copy and save

    /// The statements to copy, with a word about the one attribute that is
    /// not given away with them. No name is in the comment: one with a line
    /// break would end it.
    static func sql(_ access: AccountAccess, _ statements: [String]) -> String {
        var lines = statements.map { $0 + ";" }
        if case .postgres = access.scope.product, access.administrator == .itself {
            lines.insert("-- " + L("This account is a superuser. The statements below do not make it one."), at: 0)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The list as CSV, each row with the database and the time it was read,
    /// since it is kept as a record. Names come from the server, so cells a
    /// spreadsheet would run as a formula are protected.
    static func csv(_ access: AccountAccess, readAt: Date) -> String {
        let user = access.account.name.text
        var rows: [[String]] = []
        if let administrator = access.administrator {
            rows.append([user, level(.server), L("Whole server"), L("All rights"), Self.administrator(administrator), ""])
        }
        for role in access.roles {
            rows.append([user, L("Role"), role.name.text, "", path(AccessEntry.shownRoles(role.path)), ""])
        }
        for object in access.objects {
            let note = object.missingGate.map(gate) ?? ""
            for entry in object.entries {
                rows.append([user, level(object.object.level), name(object.object), privileges(entry), source(entry), note])
            }
        }
        if let incomplete = Self.incomplete(access.scope) { rows.append([user, "", "", "", "", incomplete]) }
        let columns = [L("User"), L("Level"), L("Object"), L("Privileges"), L("Source"), L("Note")]
        return csv(columns, rows, access.scope, readAt)
    }

    static func csv(_ table: TableRef, _ access: [TableAccess], scope: AccessScope, readAt: Date) -> String {
        let name = [table.database, table.name].compactMap { $0 }.joined(separator: ".")
        var rows: [[String]] = access.map { [name, $0.account.name.text, verbs($0), reasons($0).joined(separator: "; ")] }
        if let incomplete = Self.incomplete(scope) { rows.append([name, "", "", incomplete]) }
        return csv([L("Table"), L("User"), L("Access"), L("Source")], rows, scope, readAt)
    }

    private static func csv(_ columns: [String], _ rows: [[String]], _ scope: AccessScope, _ readAt: Date) -> String {
        let place = [scope.database ?? "", readAt.formatted(.iso8601)]
        return ClipboardFormatter.csv(
            columns: (columns + [L("Database"), L("Read at")]).map { ColumnMeta(name: $0, declaredType: "text") },
            rows: rows.map { ($0 + place).map(BerryValue.text) }
        )
    }

    /// Why an account reaches a table, one line per way.
    static func reasons(_ access: TableAccess) -> [String] {
        var lines = access.administrator.map { [administrator($0)] } ?? []
        lines += access.entries.map { "\(name($0.grant.object)): \(privileges($0)) – \(source($0))" }
        if let missing = access.missingGate { lines.append(gate(missing)) }
        return lines
    }
}
