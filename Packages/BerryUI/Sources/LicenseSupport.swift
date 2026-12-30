import BerryLicense
import Foundation
import SwiftUI

extension LicenseManager {
    /// Backend root for license + AI gateway, which share one host. Nil in a
    /// copy built without it (`BerryService`).
    nonisolated static func backendURL() -> URL? { BerryService.current?.address }

    /// Builds the app's license manager against the configured backend.
    @MainActor
    static func makeDefault() -> LicenseManager {
        LicenseManager(client: LicenseClient(baseURL: backendURL()))
    }
}

extension AppStorePurchases {
    /// One controller for the whole app: the launch listener and every
    /// window's License sheet share its in-flight redeems, so a transaction
    /// is never posted twice at once.
    ///
    /// After a credit it refreshes the stored license with the bearer
    /// token; each window then refreshes its own manager.
    @MainActor public static let shared = AppStorePurchases(
        store: LiveStoreKit(),
        client: LicenseClient(baseURL: LicenseManager.backendURL()),
        license: LicenseManager.makeDefault()
    )
}

/// The Mac App Store build has no license or license key: AI opens by
/// signing in with an email address, and AI credit is bought through in-app
/// purchase. Its text names the account instead, and the direct download
/// keeps its license wording. Each text takes the build as a parameter so a
/// test can check both variants from either build.
public enum LicenseWording {
    /// Stands above the amounts of AI credit. An app built on this package can
    /// set its own text, before the first window opens. The argument is true in
    /// the App Store build, where the text may name no other way to pay
    /// (`AppStoreCreditSection`).
    @MainActor public static var creditNote: (_ appStore: Bool) -> String = { _ in
        L("BerryDB is free to use. You only pay for the AI you actually use, billed at cost plus a small margin — BerryDB hosts and manages the AI infrastructure for you.")
    }

    /// Follows the length of a trial in `trialTerms`. Set like `creditNote`.
    /// The argument is `SignInCodeResponse.trialUnlocks`.
    @MainActor public static var trialNote: ((_ unlocks: Bool?) -> String?)?

    /// Stands at the code step: confirming the code is what starts a trial.
    /// The server does not say whether this address gets one, which would tell
    /// a stranger who has an account, so the text says who does. Nil when
    /// there is nothing to add to the email step.
    @MainActor static func trialTerms(days: Int?, unlocks: Bool?) -> String? {
        let length: String? = switch days {
        case 1?: L("A new address starts a free trial on a Mac that has not had one. It lasts 1 day, or until its AI allowance is used up.")
        case let days? where days > 1:
            L("A new address starts a free trial on a Mac that has not had one. It lasts \(days) days, or until its AI allowance is used up.")
        default: nil
        }
        let parts = [length, trialNote?(unlocks)].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static var isAppStoreBuild: Bool { LicenseView.showsAppStorePacks }

    static func sheetTitle(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("BerryDB Account") : L("BerryDB License")
    }

    static func sheetSystemImage(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? "person.crop.circle" : "key.fill"
    }

    /// The toolbar's help text and accessibility label for the button that
    /// opens the sheet.
    static func sheetButtonLabel(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("Account") : L("License")
    }

    static func openSheetButton(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("Open Account") : L("Open License")
    }

    static func sheetMenuItem(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("Account…") : L("License Details…")
    }

    static func noEntitlementShortLabel(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("Sign In") : L("Unlicensed")
    }

    static func noEntitlementTitle(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("Not signed in") : L("Not activated")
    }

    static func signInSectionTitle(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("Sign In") : L("Activate")
    }

    static func aiGateTitle(appStore: Bool = isAppStoreBuild) -> String {
        appStore ? L("AI needs a free trial or AI credit") : L("AI needs a trial or license")
    }

    /// The command palette's reply, shown away from the AI panel, so it
    /// points to AI settings for the on-device switch.
    static func noCloudAccessFromSettings(appStore: Bool = isAppStoreBuild) -> String {
        appStore
            ? L("On-device AI is off, and this Mac has no free trial or AI credit for cloud AI. Turn on-device back on in AI settings, or sign in or add AI credit in BerryDB Account.")
            : L("On-device AI is off, and there's no trial or license for cloud AI. Turn on-device back on in AI settings, or add a trial, license, or credit in License settings.")
    }

    /// Shown in the AI panel, below the toggle that turns on-device back on.
    static func noCloudAccessInPanel(appStore: Bool = isAppStoreBuild) -> String {
        appStore
            ? L("On-device AI is off, and this Mac has no free trial or AI credit for cloud AI. Turn on-device back on above, or sign in or add AI credit in BerryDB Account to use cloud AI instead.")
            : L("On-device AI is off, and there's no trial or license for cloud AI. Turn on-device back on above, or add a trial, license, or credit in License settings to use cloud AI instead.")
    }

    static func editNeedsCloudAI(appStore: Bool = isAppStoreBuild) -> String {
        appStore
            ? L("Editing needs cloud AI — on-device doesn't support it yet. Sign in or add AI credit in BerryDB Account to edit this message.")
            : L("Editing needs cloud AI — on-device doesn't support it yet. Add a trial, license, or credit in License settings to edit this message.")
    }

    static func askNeedsAccess(appStore: Bool = isAppStoreBuild) -> String {
        appStore
            ? L("The assistant needs a free trial, AI credit or Apple Intelligence. Its panel shows how to start.")
            : L("The assistant needs a trial, a license or Apple Intelligence. Its panel shows how to start.")
    }

    static func deletionCancellableUntilPurge(_ date: String, appStore: Bool = isAppStoreBuild) -> String {
        appStore
            ? L("The account data will be deleted on \(date). Until then, the deletion can be cancelled from the BerryDB Account window with the account's email address.")
            : L("The account data will be deleted on \(date). Until then, the deletion can be cancelled from the License window with the account's email address.")
    }

    static func deletionCancellableBullet(appStore: Bool = isAppStoreBuild) -> String {
        appStore
            ? L("Until the deletion date, the deletion can be cancelled from the BerryDB Account window with the account's email address.")
            : L("Until the deletion date, the deletion can be cancelled from the License window with the account's email address.")
    }

    static func deletionCancelledSignInAgain(appStore: Bool = isAppStoreBuild) -> String {
        appStore
            ? L("The deletion is cancelled. Sign in again on this Mac with the account's email address.")
            : L("The deletion is cancelled. Sign in again on this Mac with the license key or the trial email.")
    }
}

extension LicenseStatus {
    /// Short label for the toolbar badge.
    var shortLabel: String {
        switch self {
        case .none: LicenseWording.noEntitlementShortLabel()
        case .trial(let days): String(localized: "Trial · \(days)d", bundle: berryModuleBundle)
 // "topup" (gap-fix): a device's token in place of the trial
        // plan once it buys AI credit — not a subscription tier, so
        // "Topup".capitalized would read oddly here.
        case .active(let plan, _): plan == "topup" ? String(localized: "Credit", bundle: berryModuleBundle) : plan.capitalized
        case .grace: String(localized: "Renew", bundle: berryModuleBundle)
        case .trialExpired: String(localized: "Trial ended", bundle: berryModuleBundle)
        case .fallback: String(localized: "Fallback", bundle: berryModuleBundle)
        }
    }

    var systemImage: String {
        switch self {
        case .none: "person.crop.circle.badge.questionmark"
        case .trial: "clock.badge"
        case .active: "checkmark.seal.fill"
        case .grace: "exclamationmark.triangle"
        case .trialExpired: "clock.badge.exclamationmark"
        case .fallback: "lock.slash"
        }
    }

    var tint: Color {
        switch self {
        case .none: .secondary
        case .trial: .blue
        case .active: .green
        case .grace: .orange
        case .trialExpired, .fallback: .red
        }
    }
}

/// An answer to a sign-in code request or confirmation. The server gives
/// `account_unavailable` there for an account pending deletion without
/// saying so, so the text names both ways out.
func signInErrorMessage(_ code: String) -> String {
    switch code {
    case "account_unavailable":
        String(localized: "This account cannot sign in right now. If a deletion is pending for it, cancel the deletion first. Otherwise contact support at info@berryhub.app.", bundle: berryModuleBundle)
    default:
        licenseErrorMessage(code)
    }
}

/// What the License sheet shows for `account_unavailable`: the sign-in text,
/// and a way to cancel the pending deletion. The server answers it on the
/// request-code route as well as the confirm route, so both steps use it.
struct AccountUnavailableOffer: Equatable {
    let message: String
    /// The address to cancel the deletion for. Nil while the request-code
    /// field holds no usable address, which leaves the cancel button
    /// disabled rather than opening a flow with an empty email.
    let cancelEmail: String?
}

func accountUnavailableOffer(
    error: String,
    step: LicenseManager.SignInStep,
    typedEmail: String
) -> AccountUnavailableOffer? {
    guard error == "account_unavailable" else { return nil }
    let email: String
    switch step {
    case .code(let sent): email = sent.trimmingCharacters(in: .whitespacesAndNewlines)
    case .email: email = typedEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return AccountUnavailableOffer(
        message: signInErrorMessage(error),
        cancelEmail: isPlausibleEmail(email) ? email : nil
    )
}

/// One `@` with text on both sides and no whitespace. The server decides
/// whether the address is real; this only keeps an empty or obviously
/// malformed field from opening the cancel flow.
private func isPlausibleEmail(_ text: String) -> Bool {
    let parts = text.split(separator: "@", omittingEmptySubsequences: false)
    return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
        && !text.contains(where: \.isWhitespace)
}

/// The words for a `ServiceRequestError` code, nil for any other text.
func serviceRequestErrorText(_ code: String, bundle: Bundle = berryModuleBundle) -> String? {
    switch ServiceRequestError(rawValue: code) {
    case .noAddress:
        String(
            localized: "This copy of BerryDB was built without the address of the BerryDB service, so cloud AI and signing in are not available. Everything else works.",
            bundle: bundle
        )
    case .redirected:
        String(
            localized: "The BerryDB service pointed to another server, and nothing was sent there. Try again later.",
            bundle: bundle
        )
    case nil:
        nil
    }
}

/// Maps a stable backend error code (or a raw message) to a localized string
/// (client renders by code). `unknown_key`, `device_limit`, `expired`,
/// `key_sent` and `restore_unavailable` answer only the license key and
/// purchase-email rows, which the App Store build does not show, so they keep
/// a single text.
func licenseErrorMessage(_ code: String, appStore: Bool = LicenseWording.isAppStoreBuild) -> String {
    if appStore, let text = appStoreLicenseErrorMessage(code) { return text }
    return switch code {
    case "unknown_key": String(localized: "License key not found", bundle: berryModuleBundle)
    case "device_limit":
        String(localized: "This license is already active on the maximum number of devices", bundle: berryModuleBundle)
    case "expired": String(localized: "This license has expired", bundle: berryModuleBundle)
    case "plan_required": String(localized: "Sign in required", bundle: berryModuleBundle)
    // `POST /v1/licenses/by-email` answers `key_sent` for every address when
    // the license server can send mail, so the reply never tells whether an
    // email bought a license, and the mail can still fail to go out. The
    // text claims neither a license nor a delivery.
    case "key_sent":
        String(localized: "If a license exists for this email, we've sent its key there. Check your inbox and spam folder.", bundle: berryModuleBundle)
    case "restore_unavailable":
        String(localized: "We can't email license keys right now. Contact support at info@berryhub.app.", bundle: berryModuleBundle)
    case "rate_limited":
        String(localized: "Too many attempts. Try again later.", bundle: berryModuleBundle)
    case "no_subscription":
        String(localized: "No subscription was found for that email or device yet.", bundle: berryModuleBundle)
    case "trial_already_used":
        String(localized: "This device has already used its free trial with a different account. Sign in with that account, or use a license key.", bundle: berryModuleBundle)
    case "account_pending_deletion":
        String(localized: "This account is scheduled for deletion.", bundle: berryModuleBundle)
    case "signin_required":
        String(localized: "Confirm your email with a sign-in code to continue.", bundle: berryModuleBundle)
    case "code_invalid":
        String(localized: "The code is not correct or has expired. Check the latest email, or send a new code.", bundle: berryModuleBundle)
    // The server stops accepting a code after too many wrong tries.
    case "code_locked":
        String(localized: "Too many wrong codes. Send a new code and try again.", bundle: berryModuleBundle)
    case "mail_unavailable":
        String(localized: "Codes cannot be emailed right now. Try again later.", bundle: berryModuleBundle)
    case "invalid_email":
        String(localized: "Enter a valid email address.", bundle: berryModuleBundle)
    case "device_required":
        String(localized: "This Mac could not be identified. Restart BerryDB and try again.", bundle: berryModuleBundle)
    case "store_error":
        String(localized: "The sign-in could not be completed. Try again in a few minutes.", bundle: berryModuleBundle)
    // Trial and device lookups answer this for an email pending deletion,
    // and on purpose say no more than that; the cancel link is in the
    // footer while signed out.
    case "account_unavailable":
        String(localized: "This account is not available. If a deletion is pending for this account, it can be cancelled below.", bundle: berryModuleBundle)
    case "transport", "badResponse":
        String(localized: "Could not reach the license server", bundle: berryModuleBundle)
    case LicenseManager.unknownPaymentPageCode:
        L("The payment page was not opened, because its address is not one of BerryDB's. Contact support at info@berryhub.app.")
    case ServiceRequestError.noAddress.rawValue, ServiceRequestError.redirected.rawValue:
        serviceRequestErrorText(code) ?? code
    case "license_verify_malformed", "license_verify_bad_base64", "license_verify_bad_payload":
        String(localized: "This license could not be read — it may be corrupted. Try activating again with your key or restoring by email.", bundle: berryModuleBundle)
    case "license_verify_bad_signature":
        String(localized: "This license was signed with a key this app doesn't recognize — it may have been issued for a different environment. Try activating again, or contact support if this keeps happening.", bundle: berryModuleBundle)
    default: code
    }
}

/// The App Store build's text for the errors its sign-in can produce whose
/// direct-download text names a license or a license key. Nil keeps the
/// shared text.
private func appStoreLicenseErrorMessage(_ code: String) -> String? {
    switch code {
    case "trial_already_used":
        L("This device has already used its free trial with a different account. Sign in with that account.")
    case "transport", "badResponse":
        L("Could not reach the BerryDB server")
    case "license_verify_malformed", "license_verify_bad_base64", "license_verify_bad_payload":
        L("The sign-in on this Mac could not be read — it may be corrupted. Sign in again with your email address.")
    case "license_verify_bad_signature":
        L("The sign-in on this Mac was signed with a key this app doesn't recognize — it may have been issued for a different environment. Sign in again, or contact support if this keeps happening.")
    // `LicenseManager` sets this text itself, untranslated, when a sign-in
    // answer was issued for another device hash.
    case LicenseManager.boundToDifferentDeviceError:
        L("This sign-in was issued for a different Mac. Sign in again on this Mac.")
    default:
        nil
    }
}
