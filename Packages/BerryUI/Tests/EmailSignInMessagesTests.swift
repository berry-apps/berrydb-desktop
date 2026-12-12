@testable import BerryAI
import BerryLicense
import Foundation
import Testing

@testable import BerryUI

@MainActor
@Suite("Email sign-in in the License sheet and AI panel")
struct EmailSignInMessagesTests {
    /// Every answer the sign-in routes give has its own text; an unmapped
    /// code would be shown to the user as the raw code.
    @Test func codeErrorsAreShownByCode() {
        let codes = [
            "code_invalid", "code_locked", "account_unavailable", "mail_unavailable",
            "rate_limited", "invalid_email", "device_required", "store_error", "signin_required",
        ]
        let messages = codes.map(licenseErrorMessage)
        for (code, message) in zip(codes, messages) {
            #expect(message != code, "\(code) has no text")
        }
        #expect(Set(messages).count == codes.count)
    }

    /// A refused sign-in for an account pending deletion says what to do,
    /// and every other answer keeps its general text.
    @Test func anUnavailableAccountAtSignInNamesTheWaysOut() {
        let message = signInErrorMessage("account_unavailable")
        #expect(message != licenseErrorMessage("account_unavailable"))
        #expect(message.contains("info@berryhub.app"))
        #expect(signInErrorMessage("code_invalid") == licenseErrorMessage("code_invalid"))
    }

    @Test func missingVerifiedFieldIsTreatedAsVerified() throws {
        let older = #"{"plan":"topup","token_quota":{"used":0,"limit":0},"balance_micros":0}"#
        let unverified = #"{"plan":"topup","token_quota":{"used":0,"limit":0},"balance_micros":0,"verified":false}"#
        func parse(_ json: String) throws -> AIPanelController.Balance? {
            let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            return AIPanelController.Balance.parse(object)
        }
        #expect(try parse(older)?.verified == true)
        #expect(try parse(unverified)?.verified == false)
    }

    /// The AI routes answer 403 with `signin_required` in `error`; the panel
    /// receives the bare code so it can offer sign-in.
    @Test func anAISignInRefusalReachesThePanelAsItsCode() {
        let error = AITransportError.badResponse(statusCode: 403, message: AISession.signInRequiredCode)
        #expect(AISession.describe(error) == "signin_required")
    }
}
