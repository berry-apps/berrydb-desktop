import BerryLicense
import Foundation
import Observation

/// One run of the emailed-code exchange that deletes the signed-in account,
/// or cancels a pending deletion while signed out. The account's tokens are
/// suspended while a deletion is pending, so the cancel requests carry the
/// email instead of a token.
///
/// The token, the pending-state update and the license re-sync are closures
/// so a test can observe them without reading or changing the login
/// Keychain item and license file of whoever runs it.
@MainActor
@Observable
final class AccountDeletionFlow {
    enum Mode: String, Identifiable {
        case delete, cancel
        var id: String { rawValue }
    }

    enum Phase: Equatable {
        /// The explanation, and for a cancel the email field.
        case start
        case codeSent
        case deleted(purgeAt: Date)
        /// `signedIn` is false when the re-sync could not put a license or
        /// token back on this Mac: the device lookup only finds accounts
        /// with a license key, so a trial or top-up account must sign in again.
        case restored(signedIn: Bool)
    }

    /// The server mails 6-digit codes.
    static let codeLength = 6

    let mode: Mode
    var email: String
    var code = ""
    private(set) var phase: Phase = .start
    private(set) var isWorking = false
    private(set) var errorMessage: String?

    private let client: LicenseClient
    private let token: () -> String?
    private let markPending: (Date) -> Void
    private let resync: () async -> Void
    private let isSignedIn: () -> Bool

    init(
        mode: Mode,
        email: String = "",
        client: LicenseClient,
        token: @escaping () -> String?,
        markPending: @escaping (Date) -> Void,
        resync: @escaping () async -> Void,
        isSignedIn: @escaping () -> Bool
    ) {
        self.mode = mode
        self.email = email
        self.client = client
        self.token = token
        self.markPending = markPending
        self.resync = resync
        self.isSignedIn = isSignedIn
    }

    var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// While a cancel code is live, the server sends no new one, yet each
    /// request still spends the hourly budget. Resend waits out the code's
    /// lifetime instead.
    static let cancelCodeLifetime: TimeInterval = 15 * 60
    private(set) var cancelCodeSentAt: Date?

    func canResend(now: Date = Date()) -> Bool {
        guard canRequestCode else { return false }
        guard mode == .cancel, let cancelCodeSentAt else { return true }
        return now.timeIntervalSince(cancelCodeSentAt) >= Self.cancelCodeLifetime
    }

    /// The digits typed so far, so a pasted code with spaces still counts.
    var enteredCode: String { code.filter(\.isASCII).filter(\.isNumber) }

    var canRequestCode: Bool {
        guard !isWorking else { return false }
        return mode == .delete || trimmedEmail.contains("@")
    }

    var canConfirm: Bool {
        !isWorking && phase == .codeSent && enteredCode.count == Self.codeLength
    }

    func requestCode(now: Date = Date()) async {
        guard canResend(now: now) else { return }
        await perform(.request) {
            switch mode {
            case .delete:
                guard let token = token() else { throw APIError(code: "plan_required", message: "") }
                _ = try await client.requestDeletionCode(token: token)
            case .cancel:
                _ = try await client.requestCancelDeletionCode(email: trimmedEmail)
                cancelCodeSentAt = now
            }
            code = ""
            phase = .codeSent
        }
    }

    func confirm() async {
        guard canConfirm else { return }
        let code = enteredCode
        await perform(.confirm) {
            switch mode {
            case .delete:
                guard let token = token() else { throw APIError(code: "plan_required", message: "") }
                let response = try await client.confirmDeletion(code: code, token: token)
                // The token is kept, not signed out: a cancel makes this
                // same token valid again.
                markPending(response.purgeDate)
                phase = .deleted(purgeAt: response.purgeDate)
            case .cancel:
                _ = try await client.confirmCancelDeletion(email: trimmedEmail, code: code)
                await resync()
                phase = .restored(signedIn: isSignedIn())
            }
        }
    }

    /// Back to the email field, for a cancel sent to the wrong address.
    func changeEmail() {
        guard mode == .cancel, !isWorking else { return }
        code = ""
        errorMessage = nil
        // The server limits live codes per email, so another address may
        // request one at once.
        cancelCodeSentAt = nil
        phase = .start
    }

    private func perform(_ step: AccountDeletionStep, _ body: () async throws -> Void) async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await body()
        } catch let error as APIError {
            errorMessage = accountDeletionErrorMessage(error, mode: mode, step: step)
        } catch {
            errorMessage = accountDeletionErrorMessage(
                APIError(code: error.localizedDescription, message: ""), mode: mode, step: step
            )
        }
    }
}

/// The purge date as the sheets show it, in the user's locale.
func accountDeletionDateText(_ date: Date) -> String {
    date.formatted(date: .long, time: .omitted)
}

/// Which request of the exchange an answer belongs to.
enum AccountDeletionStep {
    case request, confirm
}

/// Maps an answer from the account-deletion routes to a localized message.
/// A cancel answers `invalid_code` for a wrong, expired or used code, an
/// unknown email and nothing pending alike, so its text names every case.
/// The fifth wrong delete code removes the code, so that text offers a new
/// one. `rate_limited` on a confirm counts code attempts, not code requests.
/// A stranger can exhaust the cancel budgets of any address, so the cancel
/// lockouts name the support address.
func accountDeletionErrorMessage(
    _ error: APIError, mode: AccountDeletionFlow.Mode, step: AccountDeletionStep
) -> String {
    switch (error.code, mode, step) {
    case ("invalid_code", .cancel, _):
        L("The code is not valid. It may be wrong or expired, or no deletion is pending for this email.")
    case ("invalid_code", .delete, _):
        L("The code is not correct. Check the latest email and try again, or send a new code.")
    case ("code_expired", _, _):
        L("The code has expired. Send a new code.")
    case ("too_many_attempts", .cancel, _):
        L("Too many wrong codes. Try again later, or contact support at info@berryhub.app.")
    case ("too_many_attempts", .delete, _), ("rate_limited", .delete, .confirm):
        L("Too many wrong codes. Try again later.")
    case ("rate_limited", .cancel, .confirm):
        L("Too many attempts. Try again later, or contact support at info@berryhub.app.")
    case ("rate_limited", .cancel, .request):
        L("Too many codes were requested. Try again later, or contact support at info@berryhub.app.")
    case ("rate_limited", .delete, .request):
        L("Too many codes were requested. Try again later.")
    default:
        accountDeletionOtherErrorMessage(error)
    }
}

private func accountDeletionOtherErrorMessage(_ error: APIError) -> String {
    switch error.code {
    case "mail_off":
        L("Codes cannot be emailed right now. Try again later.")
    case "mail_failed":
        L("The code email could not be sent. Try again in a few minutes.")
    case "invalid_email":
        L("Enter a valid email address.")
    case "email_required":
        L("This account has no email address, so it cannot be deleted from the app.")
    case APIError.accountPendingDeletion:
        if let purgeAt = error.purgeDate {
            L("This account is already scheduled for deletion on \(accountDeletionDateText(purgeAt)).")
        } else {
            L("This account is already scheduled for deletion.")
        }
    case "plan_required", "unauthorized":
        L("Sign in again to delete this account.")
    case "transport", "badResponse", ServiceRequestError.noAddress.rawValue, ServiceRequestError.redirected.rawValue:
        licenseErrorMessage(error.code)
    default:
        L("The request failed. Try again later.")
    }
}
