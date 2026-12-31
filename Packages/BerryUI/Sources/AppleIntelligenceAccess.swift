import Foundation
import Observation

/// A Mac with Apple Intelligence available can use on-device AI
/// without a paid trial/license — it costs BerryDB nothing to serve. Purely
/// local: no network call, no server-issued trial consumed. The email is
/// captured only as the same commitment step the real trial flow asks for;
/// it never leaves this machine. Nothing reads it to start a trial: a trial
/// starts only from the License sheet's trial button, with the email typed
/// there.
///
/// A UI-facing flag, not an entitlement — see
/// `AIPanelController.appleIntelligenceGranted` for the actual gate.
@MainActor
enum AppleIntelligenceAccess {
    private static let emailKey = "berry.ai.appleIntelligenceEmail"

    /// UserDefaults tells no view that the address changed, so reading it
    /// reads this too.
    @MainActor @Observable
    fileprivate final class Changes {
        var count = 0
    }

    private static let changes = Changes()

    static var grantedEmail: String? {
        _ = changes.count
        return UserDefaults.standard.string(forKey: emailKey)
    }

    static var isGranted: Bool { grantedEmail != nil }

    static func grant(email: String) {
        UserDefaults.standard.set(email, forKey: emailKey)
        // The only thing this access grants is on-device — default the
        // toggle on so it isn't immediately inert.
        UserDefaults.standard.set(true, forKey: AppPreference.usesOnDeviceModel)
        changes.count += 1
    }

    static func revoke() {
        UserDefaults.standard.removeObject(forKey: emailKey)
        changes.count += 1
    }
}
