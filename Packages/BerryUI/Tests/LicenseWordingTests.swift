import BerryLicense
import Foundation
import Testing

@testable import BerryUI

/// The Mac App Store build sells no license and takes no license key, so
/// none of its text may name one. The direct download keeps its license
/// wording unchanged.
@MainActor
@Suite("License wording")
struct LicenseWordingTests {
    private static func texts(appStore: Bool) -> [String] {
        [
            LicenseWording.sheetTitle(appStore: appStore),
            LicenseWording.sheetButtonLabel(appStore: appStore),
            LicenseWording.openSheetButton(appStore: appStore),
            LicenseWording.sheetMenuItem(appStore: appStore),
            LicenseWording.noEntitlementShortLabel(appStore: appStore),
            LicenseWording.noEntitlementTitle(appStore: appStore),
            LicenseWording.signInSectionTitle(appStore: appStore),
            LicenseWording.aiGateTitle(appStore: appStore),
            LicenseWording.noCloudAccessFromSettings(appStore: appStore),
            LicenseWording.noCloudAccessInPanel(appStore: appStore),
            LicenseWording.editNeedsCloudAI(appStore: appStore),
            LicenseWording.deletionCancellableUntilPurge("January 1, 2027", appStore: appStore),
            LicenseWording.deletionCancellableBullet(appStore: appStore),
            LicenseWording.deletionCancelledSignInAgain(appStore: appStore),
            LicenseView.unlicensedDetail(appStore: appStore),
            LicenseView.trialEndedDetail(appStore: appStore),
            LicenseWording.creditNote(appStore),
            LicenseWording.trialTerms(days: 14, unlocks: true) ?? "",
        ] + [
            "trial_already_used", "transport", "badResponse",
            "license_verify_malformed", "license_verify_bad_base64", "license_verify_bad_payload",
            "license_verify_bad_signature", LicenseManager.boundToDifferentDeviceError,
        ].map { licenseErrorMessage($0, appStore: appStore) }
    }

    @Test func appStoreTextNamesNoLicenseOrActivation() {
        for text in Self.texts(appStore: true) {
            #expect(!text.localizedCaseInsensitiveContains("licen"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("activat"), "\(text)")
        }
    }

    @Test func appStoreSheetUsesAnAccountTitleAndIcon() {
        #expect(LicenseWording.sheetTitle(appStore: true) == "BerryDB Account")
        #expect(LicenseWording.sheetSystemImage(appStore: true) != "key.fill")
        #expect(LicenseWording.noEntitlementTitle(appStore: true) == "Not signed in")
        #expect(LicenseWording.noEntitlementShortLabel(appStore: true) == "Sign In")
    }

    @Test func directDownloadKeepsItsLicenseWording() {
        #expect(LicenseWording.sheetTitle(appStore: false) == "BerryDB License")
        #expect(LicenseWording.sheetSystemImage(appStore: false) == "key.fill")
        #expect(LicenseWording.sheetButtonLabel(appStore: false) == "License")
        #expect(LicenseWording.openSheetButton(appStore: false) == "Open License")
        #expect(LicenseWording.sheetMenuItem(appStore: false) == "License Details…")
        #expect(LicenseWording.noEntitlementShortLabel(appStore: false) == "Unlicensed")
        #expect(LicenseWording.noEntitlementTitle(appStore: false) == "Not activated")
        #expect(LicenseWording.signInSectionTitle(appStore: false) == "Activate")
        #expect(LicenseWording.aiGateTitle(appStore: false) == "AI needs a trial or license")
        #expect(licenseErrorMessage("transport", appStore: false) == "Could not reach the license server")
        #expect(licenseErrorMessage(LicenseManager.boundToDifferentDeviceError, appStore: false)
            == LicenseManager.boundToDifferentDeviceError)
    }

    @Test func theNotesAreThoseOfThisPackageUntilAnAppSetsItsOwn() {
        for appStore in [true, false] {
            #expect(LicenseWording.creditNote(appStore).hasPrefix("BerryDB is free to use. You only pay for the AI"))
        }
        #expect(LicenseWording.trialTerms(days: nil, unlocks: nil) == nil)
    }

    /// The sentence names a new address, so it holds for one that has had a
    /// trial. No length means no sentence, never a guessed one.
    @Test func theCodeStepSaysHowLongATrialLastsWhenTheServerDoes() {
        #expect(LicenseWording.trialTerms(days: 14, unlocks: true)?.contains("It lasts 14 days,") == true)
        #expect(LicenseWording.trialTerms(days: 1, unlocks: nil)?.contains("It lasts 1 day,") == true)
        for days in [nil, 0, -1] {
            #expect(LicenseWording.trialTerms(days: days, unlocks: true) == nil)
        }
    }

    /// Set and put back without a suspension, so no other test sees it.
    @Test func theNoteOfAnAppFollowsTheLengthAndGetsTheServersAnswer() {
        LicenseWording.trialNote = { $0 == false ? nil : "Note." }
        defer { LicenseWording.trialNote = nil }
        #expect(LicenseWording.trialTerms(days: 14, unlocks: true)?.hasSuffix("is used up. Note.") == true)
        #expect(LicenseWording.trialTerms(days: 14, unlocks: false)?.hasSuffix("is used up.") == true)
        #expect(LicenseWording.trialTerms(days: nil, unlocks: nil) == "Note.")
        #expect(LicenseWording.trialTerms(days: nil, unlocks: false) == nil)
    }

    @Test func documentationAndPrivacyLinksUseTheServedPaths() {
        #expect(BerryLinks.documentation.absoluteString == "https://db.berryhub.app/docs")
        #expect(BerryLinks.privacyPolicy.absoluteString == "https://db.berryhub.app/privacy")
    }

    private func localized(_ key: String, in language: String) -> String? {
        guard let path = berryModuleBundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path)
        else { return nil }
        let missing = "\u{0}missing"
        let value = bundle.localizedString(forKey: key, value: missing, table: nil)
        return value == missing ? nil : value
    }

    private static let keys = [
        "BerryDB Account", "Account", "Open Account", "Account…", "Not signed in",
        "AI needs a free trial or AI credit",
        "On-device AI is off, and this Mac has no free trial or AI credit for cloud AI. Turn on-device back on in AI settings, or sign in or add AI credit in BerryDB Account.",
        "On-device AI is off, and this Mac has no free trial or AI credit for cloud AI. Turn on-device back on above, or sign in or add AI credit in BerryDB Account to use cloud AI instead.",
        "Editing needs cloud AI — on-device doesn't support it yet. Sign in or add AI credit in BerryDB Account to edit this message.",
        "This device has already used its free trial with a different account. Sign in with that account.",
        "Could not reach the BerryDB server",
        "The sign-in on this Mac could not be read — it may be corrupted. Sign in again with your email address.",
        "The sign-in on this Mac was signed with a key this app doesn't recognize — it may have been issued for a different environment. Sign in again, or contact support if this keeps happening.",
        "This sign-in was issued for a different Mac. Sign in again on this Mac.",
        "Privacy Policy", "Privacy Policy:",
    ]

    @Test func everyStringIsTranslatedForEveryShippedLanguage() throws {
        for key in Self.keys {
            #expect(localized(key, in: "en") == key)
            let vietnamese = try #require(localized(key, in: "vi"), "vi.lproj has no entry for \(key)")
            #expect(vietnamese != key)
        }
    }
}
