import BerryCore
import BerryDriverKit
import SwiftUI

/// Create-user form: username/password, host
/// (MySQL only — `` `user`@`host` ``), and an optional list of initial grants
/// chosen from what the engine can grant. The generated SQL is
/// ALWAYS shown before Create, same "preview before apply" rule as
/// `TableDesignerSheet` — `preview`/`onApply` follow that exact
/// calling convention so the caller wires this the same way.
struct UserDesignerSheet: View {
    let session: Session?
    let driver: DriverID
    /// What the engine can grant; the section is hidden when it is empty.
    let grantOptions: [GrantOption]
    /// The statements as shown, the password masked.
    let preview: (UserDesign) -> [String]
    /// The dialect's reason it cannot create the design, such as a MySQL
    /// password with a backslash while the session's `sql_mode` is unknown.
    /// The preview is empty then, so the reason is shown in the footer and
    /// Create stays disabled.
    let rejection: (UserDesign) -> String?
    /// The databases the new account is to open, nil on an engine whose
    /// accounts are no logins. It then makes the account in place of
    /// `onApply`.
    let databases: LoginDatabasesModel?
    let onApply: (UserDesign) async -> String?
    let onClose: () -> Void

    @State private var design = UserDesign()
    @State private var applyError: String?
    @State private var isApplying = false

    /// An account that is made in one database gets no role of the server.
    private var offered: [GrantOption] { databases?.makesUsersWithoutLogin == true ? [] : grantOptions }
    private var grantsServerRoles: Bool { offered.first?.scope == .serverRole }
    private var highPrivileges: [String] { design.highPrivileges(in: offered) }
    private var statements: [String] { databases?.plan(for: design).statements ?? preview(design) }

    private func label(of privilege: String) -> String {
        offered.first { $0.id == privilege }?.label ?? privilege
    }

    var body: some View {
        // The login is there and a database is missing: what is left is the
        // same as for any other login.
        if let databases, databases.login != nil, !databases.makesUsersWithoutLogin {
            LoginDatabasesSheet(session: session, model: databases, onClose: onClose)
        } else {
            designer
        }
    }

    private var designer: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    form
                    previewPane
                }
                .padding(16)
            }
            Divider()
            footer
        }
        .connectionWaitBanner(session)
        .frame(width: 480, height: databases == nil ? 560 : 680)
        .task { await databases?.read() }
    }

    private var header: some View {
        HStack {
            Image(systemName: "person.badge.plus").accessibilityHidden(true)
            Text(L("New User")).font(.headline)
        }
        .padding(10)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(L("Username"), text: $design.username)
                .textFieldStyle(.roundedBorder)
            SecureField(L("Password"), text: $design.password)
                .textFieldStyle(.roundedBorder)
            if driver == .mysql {
                TextField(L("Host (optional, default %)"), text: $design.host)
                    .textFieldStyle(.roundedBorder)
            }
            if !offered.isEmpty { grantsSection }
            if let databases { databasesSection(databases) }
        }
    }

    private func databasesSection(_ databases: LoginDatabasesModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(databases.makesUsersWithoutLogin ? L("Database roles (optional)") : L("Databases it can open"))
                .font(.subheadline).fontWeight(.semibold)
            if databases.makesUsersWithoutLogin {
                Text(L("This server makes accounts in one database. The new one can open only this one:"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            LoginDatabaseChoices(model: databases)
            if !databases.makesUsersWithoutLogin, !databases.rows.contains(where: { $0.choice != nil }) {
                Text(L("With no database chosen the login can sign in, but open only those that are open to every login."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var grantsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(grantsServerRoles ? L("Server roles (optional)") : L("Privileges on a database (optional)")).font(.subheadline).fontWeight(.semibold)
                Spacer()
                Button {
                    design.grants.append(UserGrantDesign())
                } label: {
                    Image(systemName: "plus.circle")
                }
                .buttonStyle(.borderless)
                .iconName(L("Add grant"))
            }
            ForEach($design.grants) { $grant in
                HStack {
                    Picker(grantsServerRoles ? L("Server role") : L("Privilege"), selection: $grant.privilege) {
                        Text(L("Select…")).tag("")
                        ForEach(offered) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                    if grant.takesDatabase(in: offered) {
                        TextField(L("Database"), text: $grant.database)
                            .textFieldStyle(.roundedBorder)
                    } else {
                        Spacer()
                    }
                    Button {
                        design.grants.removeAll { $0.id == grant.id }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .iconName(L("Remove"), spoken: L("Remove grant \(label(of: grant.privilege))"))
                }
            }
            if !highPrivileges.isEmpty {
                Label(
                    L("High privilege: \(highPrivileges.joined(separator: ", ")). It reaches the whole server, not only one database."),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("SQL Preview")).font(.subheadline).fontWeight(.semibold)
            Text(statements.joined(separator: ";\n") + (statements.isEmpty ? "" : ";"))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(6)
        }
    }

    private var footer: some View {
        HStack {
            if let message = applyError ?? rejection(design) {
                Label(message, systemImage: "xmark.octagon.fill")
                    .font(.caption).foregroundStyle(.red)
                    .lineLimit(3)
            }
            Spacer()
            Button(L("Cancel")) { onClose() }
                .keyboardShortcut(.cancelAction)
            Button {
                guard !isApplying else { return }
                isApplying = true
                Task {
                    let isDone: Bool
                    if let databases {
                        isDone = await databases.create(design)
                        // Not needed for the databases that are missing.
                        if databases.login != nil { design.password = "" }
                        applyError = databases.report.first { $0.weight == .stop }?.text
                    } else {
                        applyError = await onApply(design)
                        isDone = applyError == nil
                    }
                    isApplying = false
                    if isDone { onClose() }
                }
            } label: {
                if isApplying { ProgressView().controlSize(.small) } else { Text(L("Create")) }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(!design.isValid(grantOptions: offered) || rejection(design) != nil || isApplying)
            .startsWrite()
        }
        .padding(10)
    }
}
