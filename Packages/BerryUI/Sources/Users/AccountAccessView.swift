import BerryCore
import BerryDriverKit
import SwiftUI

/// What the chosen account can do and where each privilege comes from.
struct AccountAccessView: View {
    let access: AccountAccess
    let readAt: Date
    /// Shows another account or role that this one names.
    let open: (AccountName) -> Void
    /// Nil where the engine has no such change.
    let onChange: (() -> Void)?
    /// Nil where the account is no login, or the engine has none.
    var databases: LoginDatabasesModel?
    var onOpenDatabases: () -> Void = {}
    /// The statements that give the account its own privileges again.
    let statements: () -> [String]
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: access.account.name.text).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: UserAccessText.kind(access)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    if let onChange {
                        Button(L("Change Access…"), action: onChange)
                            .controlSize(.small)
                            .disabled(UserAccessText.accessRefusal(access.account) != nil)
                            .help(UserAccessText.accessRefusal(access.account) ?? "")
                            .startsWrite()
                    }
                    exportMenu
                }
                if let administrator = access.administrator {
                    AccessNote(text: UserAccessText.administrator(administrator, isAboveList: !access.objects.isEmpty), symbol: "crown.fill", color: .orange)
                }
                if let incomplete = UserAccessText.incomplete(access.scope) {
                    AccessNote(text: incomplete, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                if let coverage = UserAccessText.coverage(access.scope) {
                    Text(verbatim: coverage).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: UserAccessText.notIncluded(access.scope.product)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField(L("Filter objects"), text: $filter).textFieldStyle(.roundedBorder).controlSize(.small)
            }
            .padding(10)
            Divider()
            List {
                memberships(L("In the roles"), access.roles)
                memberships(L("Members"), access.members)
                if access.account.kind == .role, access.members.isEmpty {
                    Text(L("Nobody is in this role.")).foregroundStyle(.secondary)
                }
                if let databases { LoginDatabasesSection(model: databases, onOpen: onOpenDatabases) }
                Section(L("Access")) {
                    if objects.isEmpty {
                        Text(access.objects.isEmpty ? UserAccessText.noPrivileges(access.scope) : L("No object matches the filter."))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(objects) { ObjectAccessRow(access: $0) }
                }
            }
            .listStyle(.inset)
        }
    }

    private var objects: [ObjectAccess] {
        guard !filter.isEmpty else { return access.objects }
        return access.objects.filter { UserAccessText.name($0.object).localizedStandardContains(filter) }
    }

    @ViewBuilder
    private func memberships(_ title: String, _ paths: [MembershipPath]) -> some View {
        if !paths.isEmpty {
            Section(title) {
                ForEach(paths, id: \.self) { membership in
                    let shown = AccessEntry.shownRoles(membership.path, of: access.account.name)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack {
                            Button { open(membership.name) } label: { Text(verbatim: UserAccessText.path(shown)).lineLimit(2) }
                                .buttonStyle(.link)
                                .help(L("Show \(membership.name.text)"))
                            if !membership.isActive {
                                Text(L("only after SET ROLE")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if let reason = AccessRisk.Reason(ofRole: membership.name, in: access.scope) {
                            AccessNote(text: AccessReviewText.why(reason), symbol: "exclamationmark.triangle.fill", color: .orange)
                        }
                    }
                }
            }
        }
    }

    private var exportMenu: some View {
        Menu(L("Export")) {
            Button(L("Copy as CSV")) { GridCopy.write(UserAccessText.csv(access, readAt: readAt), formulaProtected: true) }
            Button(L("Copy as SQL")) { GridCopy.write(UserAccessText.sql(access, statements()), formulaProtected: false) }
                .disabled(!access.hasStatements)
            Button(L("Save as CSV…")) {
                AccessExport.save(UserAccessText.csv(access, readAt: readAt), named: access.account.name.text)
            }
        }
        .fixedSize()
        .controlSize(.small)
    }
}

/// Who can reach the chosen table, and how.
struct TableAccessView: View {
    let table: TableRef
    let access: [TableAccess]
    let scope: AccessScope
    let readAt: Date
    let open: (AccountName) -> Void
    @State private var filter = ""

    private var name: String { [table.database, table.name].compactMap { $0 }.joined(separator: ".") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Menu(L("Export")) {
                        Button(L("Copy as CSV")) { GridCopy.write(csv, formulaProtected: true) }
                        Button(L("Save as CSV…")) { AccessExport.save(csv, named: name) }
                    }
                    .fixedSize()
                    .controlSize(.small)
                }
                if let incomplete = UserAccessText.incomplete(scope) {
                    AccessNote(text: incomplete, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                if let coverage = UserAccessText.coverage(scope) {
                    Text(verbatim: coverage).font(.caption).foregroundStyle(.secondary)
                }
                Text(verbatim: UserAccessText.reach(access)).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: UserAccessText.notIncluded(scope.product)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField(L("Filter users"), text: $filter).textFieldStyle(.roundedBorder).controlSize(.small)
            }
            .padding(10)
            Divider()
            List {
                ForEach(shown.filter { !$0.isOpenToAll }) { line($0) }
                let likeAll = shown.filter(\.isOpenToAll)
                if let first = likeAll.first {
                    Section {
                        DisclosureGroup {
                            ForEach(likeAll) { title($0) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(L("\(likeAll.count) more like every account")).fontWeight(.medium)
                                reasons(first)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private var shown: [TableAccess] {
        filter.isEmpty ? access : access.filter { $0.account.name.text.localizedStandardContains(filter) }
    }

    private var csv: String { UserAccessText.csv(table, access, scope: scope, readAt: readAt) }

    private func line(_ row: TableAccess) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { title(row); Spacer(); verbs(row) }
                VStack(alignment: .leading, spacing: 2) { title(row); verbs(row) }
            }
            reasons(row)
        }
        .padding(.vertical, 2)
    }

    private func reasons(_ row: TableAccess) -> some View {
        ForEach(UserAccessText.reasons(row), id: \.self) { reason in
            Text(verbatim: reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func title(_ row: TableAccess) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Button { open(row.account.name) } label: { Text(verbatim: row.account.name.text).fontWeight(.medium).lineLimit(1) }
                .buttonStyle(.link)
                .help(L("Show \(row.account.name.text)"))
            if let signIn = UserAccessText.signIn(row.account) { Text(verbatim: signIn).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func verbs(_ row: TableAccess) -> some View {
        Text(verbatim: UserAccessText.verbs(row)).lineLimit(1)
            .foregroundStyle(row.verbs.isEmpty && row.columnVerbs.isEmpty ? .secondary : .primary)
    }
}

/// One object with what counts for it, and each way it is held below.
private struct ObjectAccessRow: View {
    let access: ObjectAccess

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: UserAccessText.level(access.object.level)).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: UserAccessText.name(access.object)).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            }
            Text(verbatim: UserAccessText.effective(access)).font(.callout).fixedSize(horizontal: false, vertical: true)
            ForEach(access.entries, id: \.self) { entry in
                // The privileges again only where the ways differ in them.
                let words = access.entries.count > 1 || entry.grant.kind == .denied || !entry.isActive
                    ? UserAccessText.privileges(entry) + " – " : ""
                Text(verbatim: words + UserAccessText.source(entry))
                    .font(.caption).foregroundStyle(entry.grant.kind == .denied ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(access.fromAbove, id: \.self) { entry in
                Text(verbatim: UserAccessText.fromAbove(entry)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if access.object.level == .principal, access.effective.contains("IMPERSONATE") {
                AccessNote(text: L("It can act as this account, with all its rights."), symbol: "exclamationmark.triangle.fill", color: .orange)
            }
            if let gate = access.missingGate {
                Text(verbatim: UserAccessText.gate(gate)).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// A sentence with a sign in front that says how much it matters. Only the
/// sign has the colour: orange letters on white have a contrast of 2.3 to 1,
/// and small text needs 4.5 to 1.
struct AccessNote: View {
    let text: String
    let symbol: String
    let color: Color
    var font: Font = .caption

    var body: some View {
        Label {
            Text(databaseText: text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .font(font)
    }
}

@MainActor
enum AccessExport {
    static func save(_ text: String, named name: String) {
        guard let url = ExportPanel.chooseFile(named: name, fileExtension: "csv") else { return }
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}
