import BerryCore
import BerryDriverKit
import SwiftUI

/// Chooses the login that a database user without one gets.
struct UserReconnectSheet: View {
    let session: Session?
    @Bindable var model: UserReconnectModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "link").accessibilityHidden(true)
                Text(L("Connect the User “\(model.user.text)” to a Login")).font(.headline).lineLimit(1).truncationMode(.middle)
            }
            .padding(10)
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                if !model.report.isEmpty { AccessLines(lines: model.report) }
                if model.logins.isEmpty {
                    Text(L("There is no login with a password on this server. Create one first.")).foregroundStyle(.secondary)
                } else {
                    Picker(L("Login"), selection: $model.choice) {
                        Text(L("Select…")).tag(AccountName?.none)
                        ForEach(model.logins, id: \.self) { Text(verbatim: $0.text).tag(Optional($0)) }
                    }
                    Text(L("The user stays the same: it keeps its name, its roles and its privileges in the database “\(model.user.database ?? "")”."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    present
                    if model.canApply, let plan = model.plan { StatementPreview(statements: plan.statements) }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer
        }
        .connectionWaitBanner(session)
        .frame(width: 480)
        .frame(minHeight: 280, maxHeight: 560)
        .task(id: model.choice) { await model.check() }
    }

    @ViewBuilder
    private var present: some View {
        switch model.present {
        case .none, .read(nil): EmptyView()
        case .running: ProgressView().controlSize(.small)
        case .read(let user?):
            AccessNote(
                text: L("This login already has the user “\(user.name)” in the database. A login can have only one there."),
                symbol: "xmark.octagon.fill", color: .red
            )
        case .failed(let message):
            AccessNote(
                text: L("It could not be read whether this login has a user there already: \(message)"),
                symbol: "exclamationmark.triangle.fill", color: .orange
            )
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button(model.hasSent ? L("Close") : L("Cancel")) { onClose() }.keyboardShortcut(.cancelAction).disabled(model.isApplying)
            Button {
                Task { if await model.apply() { onClose() } }
            } label: {
                if model.isApplying { ProgressView().controlSize(.small) } else { Text(L("Connect to Login")) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canApply)
            .startsWrite()
        }
        .padding(10)
    }
}
