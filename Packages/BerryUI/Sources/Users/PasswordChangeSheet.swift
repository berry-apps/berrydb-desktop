import BerryCore
import SwiftUI

/// Asks for the new password of an account and says what comes of it.
struct PasswordChangeSheet: View {
    let session: Session?
    @Bindable var model: PasswordChangeModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "key").accessibilityHidden(true)
                Text(L("Change the Password of “\(model.accountText)”")).font(.headline).lineLimit(1).truncationMode(.middle)
            }
            .padding(10)
            Divider()
            content
            Divider()
            footer
        }
        .connectionWaitBanner(session)
        .frame(width: 480)
        .frame(minHeight: 260, maxHeight: 640)
        .task { await model.prepare() }
        .onDisappear { model.clear() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .reading:
            ProgressView().frame(maxWidth: .infinity, minHeight: 160)
        case .failed(let message):
            AccessNote(text: message, symbol: "xmark.octagon.fill", color: .red)
                .padding(16).frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
        case .changed(let message):
            VStack(alignment: .leading, spacing: 12) {
                AccessNote(text: message, symbol: "exclamationmark.triangle.fill", color: .orange)
                if !model.password.isEmpty {
                    if model.isRevealed {
                        Text(verbatim: model.password).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }
                    HStack {
                        copyButton
                        Spacer()
                        revealToggle
                    }
                    .controlSize(.small)
                }
            }
            .padding(16).frame(maxWidth: .infinity, minHeight: 160, alignment: .topLeading)
        case .ready(let plan):
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    fields
                    consequences(plan)
                    if !model.savedConnections.isEmpty { savedConnections }
                    preview(plan)
                }
                .padding(16)
            }
        }
    }

    private var copyButton: some View {
        Button(L("Copy")) { model.copy() }
            .disabled(model.password.isEmpty)
            .help(L("Copies the password and marks it as secret for clipboard managers"))
    }

    private var revealToggle: some View {
        Toggle(L("Show password"), isOn: Binding { model.isRevealed } set: { model.reveal($0) }).toggleStyle(.checkbox)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if model.isRevealed {
                    TextField(L("New password"), text: $model.password)
                    TextField(L("Repeat the new password"), text: $model.confirmation)
                } else {
                    SecureField(L("New password"), text: $model.password)
                    SecureField(L("Repeat the new password"), text: $model.confirmation)
                }
            }
            .disabled(model.holdsTheOnlyCopy)
            HStack {
                Button(L("Generate")) { model.generate() }
                    .disabled(model.holdsTheOnlyCopy)
                    .help(L("Fills both fields with a random password of 24 characters"))
                copyButton
                Spacer()
                revealToggle
            }
            .controlSize(.small)
            if model.holdsTheOnlyCopy {
                AccessNote(
                    text: L("The account may have the generated password now. Copy it before you close this sheet: it is kept nowhere else."),
                    symbol: "exclamationmark.triangle.fill", color: .orange
                )
            }
            if model.doesNotMatch {
                AccessNote(text: L("The two passwords differ."), symbol: "exclamationmark.triangle.fill", color: .orange)
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(model.isApplying)
    }

    private func consequences(_ plan: PasswordChangeModel.Plan) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.isOwn {
                AccessNote(
                    text: L("This connection signs in with this account. It stays open, and what BerryDB opens beside it uses the new password. The next time you connect you need the new password."),
                    symbol: "exclamationmark.triangle.fill", color: .orange
                )
            }
            if model.leavesOpenWindows {
                AccessNote(
                    text: L("Another window is open with this user name. It keeps the old password, because the server may take another account for it. If it is this one, connect there again."),
                    symbol: "exclamationmark.triangle.fill", color: .orange
                )
            }
            if let exposure = plan.exposure {
                AccessNote(text: exposure, symbol: "exclamationmark.triangle.fill", color: .orange)
            }
            AccessNote(
                text: L("Sessions that are already open stay open. Programs that sign in with the old password are refused from now on."),
                symbol: "info.circle", color: .secondary
            )
            AccessNote(text: plan.delivery, symbol: "info.circle", color: .secondary)
        }
    }

    private var savedConnections: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Saved connections with this account")).font(.subheadline).fontWeight(.semibold)
            ForEach(model.savedConnections) { connection in
                Toggle(L("Save the new password for “\(connection.name)”"), isOn: Binding {
                    model.chosen.contains(connection.id)
                } set: {
                    model.choose(connection, $0)
                })
                .toggleStyle(.checkbox)
            }
            Text(L("The others keep the old password and cannot sign in with it.")).font(.caption).foregroundStyle(.secondary)
            if model.isMatchedByNameOnly {
                Text(L("They have the same user name. Which account the server takes for them depends on the address they come from."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(model.isApplying)
    }

    private func preview(_ plan: PasswordChangeModel.Plan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Statement (the password is left out)")).font(.subheadline).fontWeight(.semibold)
            Text(verbatim: plan.preview)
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
            if let problem = model.problem {
                Label { Text(verbatim: problem) } icon: { Image(systemName: "xmark.octagon.fill") }
                    .font(.caption).foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if model.plan == nil {
                Button(L("Close")) { onClose() }.keyboardShortcut(.cancelAction).disabled(model.holdsTheOnlyCopy)
            } else {
                // Escape does not throw away the only copy of a password.
                Button(L("Cancel")) { onClose() }
                    .keyboardShortcut(.cancelAction).disabled(model.isApplying || model.holdsTheOnlyCopy)
                Button {
                    Task {
                        await model.apply()
                        if model.isFinished { onClose() }
                    }
                } label: {
                    if model.isApplying { ProgressView().controlSize(.small) } else { Text(L("Change Password")) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!model.canApply)
                .startsWrite()
            }
        }
        .padding(10)
    }
}
