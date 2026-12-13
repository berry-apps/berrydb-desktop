import BerryLicense
import Foundation
import SwiftUI

extension LicenseManager {
    nonisolated static let defaultBackend = "http://127.0.0.1:8787"

    /// Backend root for license + AI gateway (`BERRYDB_BACKEND_URL`, default
 /// local staging on:8787). Both services share one host.
    nonisolated static func backendURL() -> URL {
        if let envURL = ProcessInfo.processInfo.environment["BERRYDB_BACKEND_URL"], !envURL.isEmpty {
            return secureBackendURL(envURL)
        }
        if let plistURL = Bundle.main.object(forInfoDictionaryKey: "BERRYDB_BACKEND_URL") as? String, !plistURL.isEmpty {
            return secureBackendURL(plistURL)
        }
        return secureBackendURL(defaultBackend)
    }

    /// The bearer token (license + AI) rides `Authorization` on every backend
 /// call, so a plaintext remote host would leak it. Guard: allow
    /// https anywhere, or http only on loopback (dev); a misconfigured
    /// non-loopback `http://` URL fails safe to the local default rather than
    /// sending the token in cleartext.
    nonisolated static func secureBackendURL(_ raw: String) -> URL {
        let fallback = URL(string: defaultBackend)!
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return fallback }
        if scheme == "https" { return url }
        if scheme == "http", isLoopback(url.host) { return url }
        return fallback
    }

    nonisolated private static func isLoopback(_ host: String?) -> Bool {
        guard let host else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// Signature-verification key (`BERRYDB_LICENSE_PUBLIC_KEY`) — must match
    /// whatever `BERRYDB_LICENSE_SEED` the target backend signs with (fetch
    /// the current value from `GET /v1/license-public-key`, not a secret).
    /// Falls back to the built-in dev key, which matches the local backend's
    /// own fallback when its `BERRYDB_LICENSE_SEED` is unset — so this only
    /// needs setting alongside `BERRYDB_BACKEND_URL` when pointing elsewhere.
    ///
    /// Checks Info.plist same as `backendURL()`, not just the environment —
    /// a Finder-launched, notarized `.app` never inherits the shell env a
    /// dev sets in `.env`/`deploy/.env`, so an env-only lookup silently fell
    /// back to the dev key for every real distributed build (the dev key
    /// doesn't match production's real signing key), breaking activation/
    /// trial/top-up client-side signature verification for every real user.
    /// `scripts/make_app.sh` embeds it into Info.plist when set.
    nonisolated static func publicKeyBase64() -> String {
        if let envKey = ProcessInfo.processInfo.environment["BERRYDB_LICENSE_PUBLIC_KEY"], !envKey.isEmpty {
            return envKey
        }
        if let plistKey = Bundle.main.object(forInfoDictionaryKey: "BERRYDB_LICENSE_PUBLIC_KEY") as? String, !plistKey.isEmpty {
            return plistKey
        }
        return devPublicKeyBase64
    }

    /// Builds the app's license manager against the configured backend.
    @MainActor
    static func makeDefault() -> LicenseManager {
        LicenseManager(client: LicenseClient(baseURL: backendURL()), publicKeyBase64: publicKeyBase64())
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

extension LicenseStatus {
    /// Short label for the toolbar badge.
    var shortLabel: String {
        switch self {
        case .none: String(localized: "Unlicensed", bundle: berryModuleBundle)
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

/// Maps a stable backend error code (or a raw message) to a localized string
/// (client renders by code).
func licenseErrorMessage(_ code: String) -> String {
    switch code {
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
    case "license_verify_malformed", "license_verify_bad_base64", "license_verify_bad_payload":
        String(localized: "This license could not be read — it may be corrupted. Try activating again with your key or restoring by email.", bundle: berryModuleBundle)
    case "license_verify_bad_signature":
        String(localized: "This license was signed with a key this app doesn't recognize — it may have been issued for a different environment. Try activating again, or contact support if this keeps happening.", bundle: berryModuleBundle)
    default: code
    }
}
