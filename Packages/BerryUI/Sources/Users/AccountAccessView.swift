import BerryCore
import BerryDriverKit
import SwiftUI

/// What the chosen account can do and where each privilege comes from.
struct AccountAccessView: View {
    let access: AccountAccess
    /// The statements that give the account its own privileges again.
    let statements: () -> [String]
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: access.account.name.text).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: UserAccessText.kind(access.account)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    exportMenu
                }
                if let administrator = access.administrator {
                    AccessNote(text: UserAccessText.administrator(administrator), symbol: "crown.fill", color: .orange)
                }
                if let incomplete = UserAccessText.incomplete(access.scope) {
                    AccessNote(text: incomplete, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                if let coverage = UserAccessText.coverage(access.scope) {
                    Text(verbatim: coverage).font(.caption).foregroundStyle(.secondary)
                }
                TextField(L("Filter objects"), text: $filter).textFieldStyle(.roundedBorder).controlSize(.small)
            }
            .padding(10)
            Divider()
            List {
                memberships(L("In the roles"), access.roles)
                if access.account.kind == .role {
                    memberships(L("Members"), access.members)
                    if access.members.isEmpty { Text(L("Nobody is in this role.")).foregroundStyle(.secondary) }
                }
                Section(L("Access")) {
                    if objects.isEmpty {
                        Text(access.objects.isEmpty ? L("No privileges are recorded for this account.") : L("No object matches the filter."))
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
                    let shown = AccessEntry.shownRoles(membership.path)
                    HStack {
                        Text(verbatim: UserAccessText.path(shown)).lineLimit(2)
                        if !membership.isActive {
                            Text(L("only after SET ROLE")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var exportMenu: some View {
        Menu(L("Export")) {
            Button(L("Copy as CSV")) { GridCopy.write(UserAccessText.csv(access), formulaProtected: true) }
            Button(L("Copy as SQL")) { GridCopy.write(sql, formulaProtected: false) }
                .disabled(statements().isEmpty)
            Button(L("Save as CSV…")) { AccessExport.save(UserAccessText.csv(access), named: access.account.name.text) }
        }
        .fixedSize()
        .controlSize(.small)
    }

    private var sql: String { statements().map { $0 + ";" }.joined(separator: "\n") + "\n" }
}

/// Who can reach the chosen table, and how.
struct TableAccessView: View {
    let table: TableRef
    let access: [TableAccess]
    let scope: AccessScope

    private var name: String { [table.database, table.name].compactMap { $0 }.joined(separator: ".") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Menu(L("Export")) {
                        Button(L("Copy as CSV")) { GridCopy.write(UserAccessText.csv(table, access), formulaProtected: true) }
                        Button(L("Save as CSV…")) { AccessExport.save(UserAccessText.csv(table, access), named: name) }
                    }
                    .fixedSize()
                    .controlSize(.small)
                }
                if let incomplete = UserAccessText.incomplete(scope) {
                    AccessNote(text: incomplete, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                Text(L("\(access.count) users can reach this table or are kept from it.")).font(.caption).foregroundStyle(.secondary)
            }
            .padding(10)
            Divider()
            List(access) { row in
                VStack(alignment: .leading, spacing: 2) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline) { title(row); Spacer(); verbs(row) }
                        VStack(alignment: .leading, spacing: 2) { title(row); verbs(row) }
                    }
                    ForEach(UserAccessText.reasons(row), id: \.self) { reason in
                        Text(verbatim: reason).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
        }
    }

    private func title(_ row: TableAccess) -> some View {
        Text(verbatim: row.account.name.text).fontWeight(.medium).lineLimit(1)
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
            if let gate = access.missingGate {
                Text(verbatim: UserAccessText.gate(gate)).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// A sentence with a sign in front that says how much it matters.
struct AccessNote: View {
    let text: String
    let symbol: String
    let color: Color

    var body: some View {
        Label {
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
        .font(.caption)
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
