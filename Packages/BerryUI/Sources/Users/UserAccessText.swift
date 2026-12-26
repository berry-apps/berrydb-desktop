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
        if access.isOwner { return L("All rights") }
        return access.effective.isEmpty ? L("No access") : access.effective.joined(separator: ", ")
    }

    static func gate(_ gate: AccessGate) -> String {
        L("Out of reach: \(gate.privilege) is missing on \(name(gate.object))")
    }

    static func level(_ level: AccessObject.Level) -> String {
        switch level {
        case .server: L("Server")
        case .database: L("Database")
        case .schema: L("Schema")
        case .table: L("Table")
        case .column: L("Column")
        case .routine: L("Routine")
        }
    }

    /// Without the database where the scope already names it.
    static func name(_ object: AccessObject) -> String {
        switch object.level {
        case .server: return L("Whole server")
        case .database: return object.database ?? ""
        case .schema: return object.schema ?? ""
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
        if !access.columnVerbs.isEmpty { parts.append(L("on some columns: \(list(access.columnVerbs))")) }
        return parts.joined(separator: " · ")
    }

    private static func list(_ verbs: Set<AccessVerb>) -> String {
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

    /// The list as CSV. Names come from the server, so cells a spreadsheet
    /// would run as a formula are protected.
    static func csv(_ access: AccountAccess) -> String {
        var rows = access.roles.map { role in
            [access.account.name.text, L("Role"), role.name.text, "", path(AccessEntry.shownRoles(role.path)), ""]
        }
        if let administrator = access.administrator {
            rows.insert([access.account.name.text, level(.server), L("Whole server"), L("All rights"), Self.administrator(administrator), ""], at: 0)
        }
        for object in access.objects {
            for entry in object.entries {
                rows.append([
                    access.account.name.text, level(object.object.level), name(object.object), privileges(entry), source(entry),
                    object.missingGate.map(gate) ?? "",
                ])
            }
        }
        return csv([L("User"), L("Level"), L("Object"), L("Privileges"), L("Source"), L("Note")], rows)
    }

    static func csv(_ table: TableRef, _ access: [TableAccess]) -> String {
        let rows = access.map { row in
            [
                [table.database, table.name].compactMap { $0 }.joined(separator: "."), row.account.name.text, verbs(row),
                reasons(row).joined(separator: "; "),
            ]
        }
        return csv([L("Table"), L("User"), L("Access"), L("Source")], rows)
    }

    private static func csv(_ columns: [String], _ rows: [[String]]) -> String {
        ClipboardFormatter.csv(
            columns: columns.map { ColumnMeta(name: $0, declaredType: "text") },
            rows: rows.map { $0.map(BerryValue.text) }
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
