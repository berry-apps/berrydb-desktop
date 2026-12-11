import BerryLicense
import SwiftUI

/// The sheet for deleting the signed-in account, or for cancelling a pending
/// deletion while signed out. Both confirm with a code mailed to the
/// account's email.
struct AccountDeletionView: View {
    @State private var flow: AccountDeletionFlow
    @Environment(\.dismiss) private var dismiss

    init(flow: AccountDeletionFlow) {
        _flow = State(initialValue: flow)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: flow.mode == .delete ? "person.crop.circle.badge.xmark" : "arrow.uturn.backward.circle")
                .font(.headline)
            content
            if let error = flow.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(20)
        .frame(width: 440)
        .frame(minHeight: 320)
        // Closing mid-request would hide whether the deletion went through.
        .interactiveDismissDisabled(flow.isWorking)
    }

    private var title: String {
        flow.mode == .delete ? L("Delete Account") : L("Cancel Account Deletion")
    }

    private var isFinished: Bool {
        switch flow.phase {
        case .deleted, .restored: true
        case .start, .codeSent: false
        }
    }

    @ViewBuilder
    private var content: some View {
        switch flow.phase {
        case .start, .codeSent:
            if flow.mode == .delete {
                deletionExplanation
            } else {
                cancelExplanation
            }
            if flow.phase == .codeSent {
                codeEntry
            }
        case .deleted(let purgeAt):
            Text(L("The account is scheduled for deletion, and access has stopped on every device, this Mac included."))
                .fixedSize(horizontal: false, vertical: true)
            Text(L("The account data will be deleted on \(accountDeletionDateText(purgeAt)). Until then, the deletion can be cancelled from the License window with the account's email address."))
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .restored(let signedIn):
            Text(signedIn
                ? L("The deletion is cancelled and the account is kept.")
                : L("The deletion is cancelled. Sign in again on this Mac with the license key or the trial email."))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var deletionExplanation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Deleting the account:"))
                .font(.callout).fontWeight(.medium)
            bullet(L("Access stops immediately on every device."))
            bullet(L("Account data is deleted after 30 days."))
            bullet(L("Payment records are kept, without the email address."))
            bullet(L("Any remaining AI credit is lost when the account data is deleted."))
            bullet(L("Until the deletion date, the deletion can be cancelled from the License window with the account's email address."))
            Text(L("A confirmation code is sent to the account's email address."))
                .font(.caption).foregroundStyle(.secondary)
                .padding(.top, 4)
        }
    }

    private var cancelExplanation: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("Enter the email address of the account. If a deletion is pending for it, a code is sent there."))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField(L("Email"), text: $flow.email)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.emailAddress)
                    .disabled(flow.phase == .codeSent || flow.isWorking)
                if flow.phase == .codeSent {
                    Button(L("Change Email")) { flow.changeEmail() }
                        .controlSize(.small)
                        .disabled(flow.isWorking)
                }
            }
        }
    }

    private var codeEntry: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(flow.mode == .delete
                ? L("Enter the code from the email.")
                : L("If a deletion is pending for this email, a code has been sent to it. Enter the code."))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if flow.mode == .cancel {
                Text(L("A new code can be sent only after this one expires, 15 minutes after it was sent."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField(L("6-digit code"), text: $flow.code)
                .textFieldStyle(.roundedBorder)
                .textContentType(.oneTimeCode)
                .font(.system(.body, design: .monospaced))
                .frame(maxWidth: 160)
        }
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "•")
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    private var footer: some View {
        HStack {
            if isFinished {
                Spacer()
                Button(L("Done")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button(L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(flow.isWorking)
                Spacer()
                if flow.isWorking {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(L("Sending request"))
                }
                if flow.phase == .codeSent {
                    // Re-evaluated every few seconds so Resend comes back on
                    // by itself once a cancel code has expired.
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        Button(L("Resend Code")) { Task { await flow.requestCode() } }
                            .disabled(!flow.canResend(now: context.date))
                    }
                    confirmButton
                } else {
                    Button(L("Send Code")) { Task { await flow.requestCode() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!flow.canRequestCode)
                }
            }
        }
    }

    @ViewBuilder
    private var confirmButton: some View {
        if flow.mode == .delete {
            Button(L("Delete Account"), role: .destructive) { Task { await flow.confirm() } }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(!flow.canConfirm)
        } else {
            Button(L("Cancel Deletion")) { Task { await flow.confirm() } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!flow.canConfirm)
        }
    }
}
