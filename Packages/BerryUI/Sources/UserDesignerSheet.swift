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
    let onApply: (UserDesign) async -> String?
    let onClose: () -> Void

    @State private var design = UserDesign()
    @State private var applyError: String?
    @State private var isApplying = false

    private var grantsServerRoles: Bool { grantOptions.first?.scope == .serverRole }
    private var highPrivileges: [String] { design.highPrivileges(in: grantOptions) }
    private var statements: [String] { preview(design) }

    private func label(of privilege: String) -> String {
        grantOptions.first { $0.id == privilege }?.label ?? privilege
    }

    var body: some View {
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
        .frame(width: 480, height: 560)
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
            if !grantOptions.isEmpty { grantsSection }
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
                        ForEach(grantOptions) { option in
                            Text(option.label).tag(option.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                    if grant.takesDatabase(in: grantOptions) {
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
                    applyError = await onApply(design)
                    isApplying = false
                    if applyError == nil { onClose() }
                }
            } label: {
                if isApplying { ProgressView().controlSize(.small) } else { Text(L("Create")) }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(!design.isValid(grantOptions: grantOptions) || rejection(design) != nil || isApplying)
            .startsWrite()
        }
        .padding(10)
    }
}
