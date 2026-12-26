import BerryCore
import BerryDriverKit
import SwiftUI

/// Chooses the databases a login can open and its roles there.
struct LoginDatabasesSheet: View {
    let session: Session?
    let model: LoginDatabasesModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "cylinder.split.1x2").accessibilityHidden(true)
                Text(L("Databases of the Login “\(model.login?.text ?? "")”")).font(.headline).lineLimit(1).truncationMode(.middle)
            }
            .padding(10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !model.report.isEmpty { AccessLines(lines: model.report) }
                    LoginDatabaseChoices(model: model)
                    if model.takesFromReader {
                        AccessNote(text: AccessChangeText.ownLoss, symbol: "exclamationmark.triangle.fill", color: .orange)
                    }
                    if let plan = model.plan, !plan.isEmpty { StatementPreview(statements: plan.statements) }
                }
                .padding(16)
                .disabled(model.isApplying)
            }
            Divider()
            footer
        }
        .connectionWaitBanner(session)
        .frame(width: 560)
        .frame(minHeight: 380, maxHeight: 700)
        .task { await model.read() }
    }

    private var footer: some View {
        HStack {
            LoginReadingProgress(model: model)
            Spacer()
            Button(model.hasSent ? L("Close") : L("Cancel")) { onClose() }.keyboardShortcut(.cancelAction).disabled(model.isApplying)
            Button {
                Task { await model.apply() }
            } label: {
                if model.isApplying {
                    ProgressView().controlSize(.small)
                } else {
                    Text(model.isIncomplete ? L("Try Again") : L("Apply"))
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canApply)
            .startsWrite()
        }
        .padding(10)
    }
}

struct AccessLines: View {
    let lines: [AccessChangeText.Line]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(lines, id: \.self) { AccessNote(text: $0.text, symbol: $0.symbol, color: $0.color) }
        }
        .textSelection(.enabled)
    }
}

/// How far the reading is, as long as it runs.
struct LoginReadingProgress: View {
    let model: LoginDatabasesModel

    var body: some View {
        if model.isReading {
            let progress = model.progress
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                if progress.total > 0 {
                    Text(L("\(progress.read) of \(progress.total) databases read")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// The databases to choose from, each with its roles.
struct LoginDatabaseChoices: View {
    let model: LoginDatabasesModel
    @State private var filter = ""

    private var shown: [LoginDatabasesModel.Row] {
        filter.isEmpty ? model.choosable : model.choosable.filter { $0.id.localizedStandardContains(filter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = model.loadError {
                AccessNote(text: L("The databases could not be read: \(error)"), symbol: "xmark.octagon.fill", color: .red)
            } else if model.rows.isEmpty {
                LoginReadingProgress(model: model)
            } else {
                if model.choosable.count > 10 {
                    TextField(L("Filter databases"), text: $filter).textFieldStyle(.roundedBorder).controlSize(.small)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(shown) { LoginDatabaseRow(model: model, row: $0) }
                    }
                    .padding(8)
                }
                .frame(height: min(220, CGFloat(max(shown.count, 1)) * 28 + 16))
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(6)
                Text(L("Without a role the login can open the database, but it reads only what every user may read there."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if model.rows.contains(where: { $0.isChanged && $0.choice?.contains("db_owner") == true }) {
                    AccessNote(
                        text: L("db_owner can do everything in its database, and drop it."), symbol: "exclamationmark.triangle.fill", color: .orange
                    )
                }
            }
        }
    }
}

private struct LoginDatabaseRow: View {
    let model: LoginDatabasesModel
    let row: LoginDatabasesModel.Row

    var body: some View {
        let name = row.id, isChosen = row.choice != nil, isUnread = row.content.value == nil
        let isOpen = row.roles != nil || row.database.isOwned
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if model.makesUsersWithoutLogin {
                title
            } else {
                Toggle(isOn: Binding { isOpen } set: { model.setOpen(name, $0) }) { title }
                    .toggleStyle(.checkbox)
                    .disabled(!model.canOpen(row))
            }
            Spacer(minLength: 8)
            if row.database.isOwned || row.user?.isOwner == true {
                Text(L("Owner of the database")).font(.caption).foregroundStyle(.secondary)
            } else {
                if row.roles != nil { roles }
                if let reason = LoginText.unchecked(row) {
                    Text(verbatim: reason).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(reason)
                } else if case .running = row.content {
                    ProgressView().controlSize(.mini)
                }
            }
        }
        // The roles of a database are asked for once it is chosen.
        .task(id: isChosen) {
            if isChosen, isUnread { await model.readContent(of: name) }
        }
    }

    private var title: some View {
        Text(verbatim: row.id).lineLimit(1).truncationMode(.middle)
    }

    private var roles: some View {
        let name = row.id, chosen = row.roles ?? []
        return Menu {
            ForEach(row.content.value?.roles ?? [], id: \.self) { role in
                Toggle(isOn: Binding { chosen.contains(role) } set: { model.setRole(role, $0, in: name) }) { Text(verbatim: role) }
            }
        } label: {
            Text(verbatim: LoginText.roles(chosen)).lineLimit(1).truncationMode(.tail)
        }
        .controlSize(.small)
        .frame(maxWidth: 220)
        .disabled(row.content.value == nil || !row.canChange)
        .accessibilityLabel(L("Roles in “\(row.id)”"))
    }
}

/// The databases a login comes into, below what it can do in the one that is
/// open.
struct LoginDatabasesSection: View {
    let model: LoginDatabasesModel
    /// Opens the sheet that changes them.
    let onOpen: () -> Void

    var body: some View {
        Section(L("Databases")) {
            if let error = model.loadError {
                AccessNote(text: L("The databases could not be read: \(error)"), symbol: "xmark.octagon.fill", color: .red)
            }
            LoginReadingProgress(model: model)
            ForEach(model.opened) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: row.id).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: LoginText.user(row)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .accessibilityElement(children: .combine)
            }
            if model.opened.isEmpty, !model.isReading, model.loadError == nil {
                Text(L("It has a user in none of the databases that were read.")).foregroundStyle(.secondary)
            }
            LoginUncheckedDatabases(model: model)
            Button(L("Choose Databases…"), action: onOpen).controlSize(.small).startsWrite()
        }
    }
}

/// The databases nobody can say anything about, folded where there are many.
struct LoginUncheckedDatabases: View {
    let model: LoginDatabasesModel

    var body: some View {
        let unchecked = model.unchecked
        if unchecked.count > 5 {
            DisclosureGroup(L("\(unchecked.count) databases were not checked")) { lines(unchecked) }
        } else {
            lines(unchecked)
        }
    }

    private func lines(_ rows: [LoginDatabasesModel.Row]) -> some View {
        ForEach(rows) { row in
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: row.id).lineLimit(1).truncationMode(.middle)
                Text(verbatim: LoginText.unchecked(row) ?? "").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
