import BerryCore
import BerryDriverKit
import SwiftUI

/// Drops a login once it is known which database users would stay behind
/// without one.
struct LoginDropSheet: View {
    let session: Session?
    let account: AccountInfo
    @Bindable var model: LoginDatabasesModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "person.badge.minus").accessibilityHidden(true)
                Text(L("Drop the Login “\(account.name.text)”")).font(.headline).lineLimit(1).truncationMode(.middle)
            }
            .padding(10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !model.report.isEmpty { AccessLines(lines: model.report) }
                    if !model.isDropped { consequences }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            Divider()
            footer
        }
        .connectionWaitBanner(session)
        .frame(width: 520)
        .frame(minHeight: 300, maxHeight: 640)
        .task { await model.read() }
    }

    @ViewBuilder
    private var consequences: some View {
        if let error = model.loadError {
            AccessNote(
                text: L("The databases could not be read, so users of this login may stay behind: \(error)"),
                symbol: "exclamationmark.triangle.fill", color: .orange
            )
        }
        if model.isOwn {
            AccessNote(
                text: L("You are signed in with this login. The server does not drop a login that is in use."),
                symbol: "xmark.octagon.fill", color: .red
            )
        }
        if !model.owned.isEmpty {
            AccessNote(
                text: L("It owns these databases: \(model.owned.joined(separator: ", ")). The server drops the login only after they have another owner."),
                symbol: "xmark.octagon.fill", color: .red
            )
        }
        let users = model.leftBehind
        if !users.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("These users belong to it. They stay behind without a login, with their privileges, until they are dropped or connected to another login:"))
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(users, id: \.self) { user in
                    Text(verbatim: "\(user.database): \(user.name)").font(.callout).lineLimit(1).truncationMode(.middle)
                }
                Toggle(L("Drop these users too"), isOn: $model.dropsUsers).toggleStyle(.checkbox).disabled(model.isApplying)
            }
        } else if !model.isReading, model.loadError == nil {
            Text(L("It has a user in none of the databases that were read.")).foregroundStyle(.secondary)
        }
        LoginUncheckedDatabases(model: model)
        if let plan = model.dropPlan(of: account) { StatementPreview(statements: plan.statements) }
    }

    private var footer: some View {
        HStack {
            LoginReadingProgress(model: model)
            Spacer()
            Button(model.hasSent ? L("Close") : L("Cancel")) { onClose() }.keyboardShortcut(.cancelAction).disabled(model.isApplying)
            if !model.isDropped {
                Button(role: .destructive) {
                    Task { if await model.drop(account) { onClose() } }
                } label: {
                    if model.isApplying { ProgressView().controlSize(.small) } else { Text(L("Drop Login")) }
                }
                .disabled(model.isApplying || model.isReading || model.isOwn || !model.owned.isEmpty)
                .startsWrite()
            }
        }
        .padding(10)
    }
}
