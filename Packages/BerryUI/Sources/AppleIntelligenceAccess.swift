import Foundation
import Observation

/// A Mac with Apple Intelligence available can use on-device AI without a
/// trial, a license or an account: nothing about it leaves this Mac.
///
/// A UI-facing flag, not an entitlement — see
/// `AIPanelController.appleIntelligenceGranted` for the actual gate.
@MainActor
enum AppleIntelligenceAccess {
    private static let key = "berry.ai.appleIntelligence"
    /// Versions before 1.5.0 asked for an address and kept it here. It still
    /// grants the access.
    static let addressKey = "berry.ai.appleIntelligenceEmail"

    /// UserDefaults tells no view that the access changed, so reading it
    /// reads this too.
    @MainActor @Observable
    fileprivate final class Changes {
        var count = 0
    }

    private static let changes = Changes()

    static var isGranted: Bool {
        _ = changes.count
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: key) || defaults.string(forKey: addressKey) != nil
    }

    static func grant() {
        UserDefaults.standard.set(true, forKey: key)
        // The only thing this access grants is on-device — default the
        // toggle on so it isn't immediately inert.
        UserDefaults.standard.set(true, forKey: AppPreference.usesOnDeviceModel)
        changes.count += 1
    }

    static func revoke() {
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: addressKey)
        changes.count += 1
    }
}
