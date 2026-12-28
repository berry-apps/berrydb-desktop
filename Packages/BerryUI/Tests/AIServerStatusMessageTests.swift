@testable import BerryAI
import BerryLicense
import Foundation
import Testing

@testable import BerryUI

/// An error from the AI service whose body is a proxy's HTML page reaches
/// the panel as a code with the status in it. The panel has to turn that
/// code into a translated sentence that still names the status.
@MainActor
@Suite("AI server status messages")
struct AIServerStatusMessageTests {
    private func localized(_ key: String, in language: String) -> String? {
        guard let path = berryModuleBundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path)
        else { return nil }
        let missing = "\u{0}missing"
        let value = bundle.localizedString(forKey: key, value: missing, table: nil)
        return value == missing ? nil : value
    }

    @Test func theCodeFromDescribeBecomesASentenceWithTheStatus() {
        let code = AISession.describe(AITransportError.badResponse(statusCode: 502, message: "<html></html>"))
        let text = AIPanelView.displayError(for: code)
        #expect(text != code)
        #expect(text.contains("502"))
        #expect(!text.contains(AISession.serverUnavailableCodePrefix))
    }

    @Test func theUnexpectedStatusCodeBecomesASentenceWithTheStatus() {
        let code = AISession.describe(AITransportError.badResponse(statusCode: 403, message: "<html></html>"))
        let text = AIPanelView.displayError(for: code)
        #expect(text != code)
        #expect(text.contains("403"))
        #expect(!text.contains(AISession.unexpectedStatusCodePrefix))
    }

    @Test(arguments: [ServiceRequestError.redirected, .noAddress])
    func aRequestThatWasNotSentHasASentenceInEveryLanguage(error: ServiceRequestError) throws {
        let code = AISession.describe(error)
        let english = AIPanelView.displayError(for: code, bundle: try languageBundle("en"))
        let vietnamese = AIPanelView.displayError(for: code, bundle: try languageBundle("vi"))
        #expect(code == error.rawValue)
        #expect(english != code)
        #expect(vietnamese != english)
    }

    private func languageBundle(_ language: String) throws -> Bundle {
        let path = try #require(berryModuleBundle.path(forResource: language, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    /// Resolved against vi.lproj, so a lookup that misses the `%lld` key
    /// (a changed interpolation type or wording) shows up as English text
    /// in a process that runs in English.
    @Test func theCodesBecomeTheVietnameseSentencesWithTheStatus() throws {
        let vi = try languageBundle("vi")
        let unavailable = AISession.describe(AITransportError.badResponse(statusCode: 502, message: nil))
        #expect(AIPanelView.displayError(for: unavailable, bundle: vi)
            == "Máy chủ AI tạm thời không khả dụng (HTTP 502). Hãy thử lại sau giây lát.")
        let unexpected = AISession.describe(AITransportError.badResponse(statusCode: 403, message: nil))
        #expect(AIPanelView.displayError(for: unexpected, bundle: vi)
            == "Máy chủ AI trả về trạng thái không mong đợi (HTTP 403).")
    }

    @Test func theCodesBecomeTheEnglishSentencesWithTheStatus() throws {
        let en = try languageBundle("en")
        let unavailable = AISession.describe(AITransportError.badResponse(statusCode: 502, message: nil))
        #expect(AIPanelView.displayError(for: unavailable, bundle: en)
            == "The AI Server is temporarily unavailable (HTTP 502). Please try again in a moment.")
        let unexpected = AISession.describe(AITransportError.badResponse(statusCode: 403, message: nil))
        #expect(AIPanelView.displayError(for: unexpected, bundle: en)
            == "AI Server returned an unexpected status (HTTP 403).")
    }

    @Test func anAnswerThatIsTooLargeIsExplainedInBothLanguages() throws {
        let code = AISession.streamLimitCode
        #expect(AIPanelView.displayError(for: code, bundle: try languageBundle("en")).hasPrefix("The AI service sent more"))
        #expect(AIPanelView.displayError(for: code, bundle: try languageBundle("vi")).hasPrefix("Dịch vụ AI gửi quá nhiều"))
    }

    @Test func aMissingOrCutAnswerIsExplainedInBothLanguages() throws {
        let en = try languageBundle("en"), vi = try languageBundle("vi")
        for code in [AISession.emptyAnswerCode, AISession.answerCutCode] {
            let english = AIPanelView.displayError(for: code, bundle: en)
            #expect(english != code)
            #expect(![code, english].contains(AIPanelView.displayError(for: code, bundle: vi)))
        }
    }

    @Test func whyTheModelOfThisMacGaveNoAnswerIsExplainedInBothLanguages() throws {
        let en = try languageBundle("en"), vi = try languageBundle("vi")
        let failures: [LocalModelFailure] = [.tooLong, .declined, .language, .tooManySteps, .noAnswer, .unavailable]
        for code in failures.map(\.code) {
            let english = AIPanelView.displayError(for: code, bundle: en)
            #expect(english != code)
            #expect(![code, english].contains(AIPanelView.displayError(for: code, bundle: vi)))
        }
        #expect(AIPanelView.displayError(for: LocalModelFailure.other("The model is loading.").code, bundle: vi) == "The model is loading.")
    }

    @Test func otherErrorsAreShownAsBefore() {
        #expect(AIPanelView.displayError(for: "AI Server error (HTTP 503): provider unavailable")
            == "AI Server error (HTTP 503): provider unavailable")
    }

    private static let keys = [
        "The AI Server is temporarily unavailable (HTTP %lld). Please try again in a moment.",
        "AI Server returned an unexpected status (HTTP %lld).",
    ]

    @Test func isTranslatedForEveryShippedLanguage() throws {
        for key in Self.keys {
            #expect(localized(key, in: "en") == key)
            let vietnamese = try #require(localized(key, in: "vi"), "vi.lproj has no entry for \(key)")
            #expect(vietnamese != key)
            #expect(vietnamese.contains("%lld"))
        }
    }
}
