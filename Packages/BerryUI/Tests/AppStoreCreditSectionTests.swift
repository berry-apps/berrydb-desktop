import BerryLicense
import Foundation
import Testing

@testable import BerryUI

@MainActor
@Suite("App Store credit section")
struct AppStoreCreditSectionTests {
    @Test func everyIssueHasAMessage() {
        let messages = AppStoreRedeemIssue.allCases.map(AppStoreCreditSection.message(for:))
        #expect(messages.allSatisfy { !$0.isEmpty })
        #expect(Set(messages).count == AppStoreRedeemIssue.allCases.count)
    }

    @Test func otherAccountMessageNamesTheCause() {
        #expect(AppStoreCreditSection.message(for: .otherAccount).contains("another BerryDB account"))
    }

    @Test func signInRequiredMessageAsksForEmail() {
        let message = AppStoreCreditSection.message(for: .signInRequired)
        #expect(message.contains("email"))
        // The trial row it could point to is not shown in every state.
        #expect(!message.contains("above"))
    }

    @Test func refundedAndHeldMessagesNameTheirCause() {
        #expect(AppStoreCreditSection.message(for: .refunded).contains("refunded"))
        #expect(AppStoreCreditSection.message(for: .held).contains("on hold"))
    }

    /// The suite also runs with BERRYDB_APP_STORE=1 (CI runs only the
    /// default build), so the expectation follows the build being tested.
    private static let isAppStoreBuild: Bool = {
        #if APP_STORE
        true
        #else
        false
        #endif
    }()

    /// The direct download keeps its own checkout and never shows the App
    /// Store packs.
    @Test func packsAreShownOnlyInTheAppStoreBuild() {
        #expect(LicenseView.showsAppStorePacks == Self.isAppStoreBuild)
    }

    /// The purchase-email restore mails a license key, which only the
    /// direct download can enter, so it is shown only there.
    @Test func purchaseEmailRestoreIsShownOnlyInTheDirectDownload() {
        #expect(LicenseView.showsPurchaseEmailRestore == !Self.isAppStoreBuild)
    }

    @Test func statusTextOfTheAppStoreBuildDoesNotMentionALicenseKey() {
        for text in [LicenseView.unlicensedDetail(appStore: true), LicenseView.trialEndedDetail(appStore: true)] {
            #expect(!text.contains("license key"))
        }
        #expect(LicenseView.unlicensedDetail(appStore: false).contains("license key"))
    }

    /// The server answers `capped` only for a test purchase that added no
    /// credit at all, so the text must not say credit was added.
    @Test func cappedMessageSaysNoCreditWasAdded() {
        let capped = AppStoreCreditSection.creditedMessage(capped: true)
        #expect(capped.contains("No AI credit was added"))
        #expect(capped.contains("limit for test purchases"))
        #expect(AppStoreCreditSection.creditedMessage(capped: false) == "AI credit added.")
    }
}

@Suite("App Store credit strings")
struct AppStoreCreditStringsTests {
    private func localized(_ key: String, in language: String) -> String? {
        guard let path = berryModuleBundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path)
        else { return nil }
        let missing = "\u{0}missing"
        let value = bundle.localizedString(forKey: key, value: missing, table: nil)
        return value == missing ? nil : value
    }

    private static let keys = [
        "Sign in with your email address to buy AI credit. A purchase already made is added after signing in.",
        "The App Store could not verify this purchase. Contact support if you were charged.",
        "This purchase is not linked to a BerryDB account, so it cannot be credited automatically. Contact support at info@berryhub.app.",
        "This account has no email address, and AI credit is added to an account by its email address. Sign in with an email address to buy AI credit.",
        "Questions or ideas? Join the BerryDB community.",
        "This purchase was made by another BerryDB account. Sign in with that account on this Mac to receive the credit.",
        "The purchase is on hold and has not been credited yet. It is credited when it is confirmed. For help, contact info@berryhub.app.",
        "The App Store refunded this purchase, so it adds no credit.",
        "This purchase is not an AI credit pack and adds no credit.",
        "This account is scheduled for deletion and cannot receive credit. Cancel the deletion to receive it.",
        "The purchase could not be finished right now. A payment the App Store took is kept and added automatically once BerryDB confirms it.",
        "AI credit packs are not available right now. Try again later.",
        "Waiting for the App Store…",
        "Waiting for approval. The credit is added once the purchase is approved.",
        "AI credit added.",
        "No AI credit was added because this account has reached the limit for test purchases.",
        "Loading packs…",
        "Purchases are processed by the App Store.",
        "Already bought credit? Sign in with the same email address.",
        "Sign in with your email address. A new address starts a free trial.",
        "A sign-in code is emailed to this address. A new address starts a free trial.",
        "A new address starts a free trial on a Mac that has not had one. It lasts 1 day, or until its AI allowance is used up.",
        "A new address starts a free trial on a Mac that has not had one. It lasts %lld days, or until its AI allowance is used up.",
        "Enter the code sent to %@.",
        "Send a New Code",
        "Use a Different Email",
        "Confirm your email with a sign-in code to use this account's AI credit on this Mac.",
        "Confirm your email with a sign-in code to use AI on this Mac.",
        "The code is not correct or has expired. Check the latest email, or send a new code.",
        "Too many wrong codes. Send a new code and try again.",
        "This account cannot sign in right now. If a deletion is pending for it, cancel the deletion first. Otherwise contact support at info@berryhub.app.",
        "Your free trial has ended. Add AI credit below to keep using AI.",
    ]

    @Test func everyStringIsTranslatedForEveryShippedLanguage() throws {
        for key in Self.keys {
            #expect(localized(key, in: "en") == key)
            let vietnamese = try #require(localized(key, in: "vi"), "vi.lproj has no entry for \(key)")
            #expect(vietnamese != key)
        }
    }
}
