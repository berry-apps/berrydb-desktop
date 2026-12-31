@testable import BerryAI
import BerryLicense
import BerryStore
import Foundation
import Testing

@testable import BerryUI

/// The consent screen is the one place that tells a user what the assistant
/// does with their database before AI is turned on, so its wording has to
/// match the defaults the executor actually runs with. Main-actor isolated
/// because the message is a static of a SwiftUI view.
@MainActor
@Suite("AI consent message")
struct AIConsentMessageTests {
    /// The text for `key` in one localization of the BerryUI resource bundle,
    /// or nil when that localization has no entry for it.
    private func localized(_ key: String, in language: String) -> String? {
        guard let path = berryModuleBundle.path(forResource: language, ofType: "lproj"),
              let bundle = Bundle(path: path)
        else { return nil }
        let missing = "\u{0}missing"
        let value = bundle.localizedString(forKey: key, value: missing, table: nil)
        return value == missing ? nil : value
    }

    @Test func saysReadOnlyQueriesRunWithoutAskingWhileThatIsTheDefault() throws {
        let message = AIPanelView.consentMessage
        let controller = AIPanelController(
            license: LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!)),
            backendURL: URL(string: "https://example.invalid")!,
            store: try BerryStore(path: ":memory:")
        )
        #expect(controller.autoApproveSelects, "the default a connection without saved settings gets")
        #expect(QueryToolExecutor.Options().autoApproveSelects)
        #expect(message.contains("without asking"))
        #expect(message.contains("Auto-run safe SELECTs"), "names the switch that turns it off")
    }

    @Test func saysHowManyResultRowsTheAssistantSees() {
        #expect(AIPanelView.consentMessage.contains("up to \(QueryToolExecutor.sampleLimit) rows"))
    }

    /// Whether a statement needs approval rests on a read-only check of its
    /// text, so the screen promises approval only for what that check does
    /// not pass, not for every other statement.
    @Test func promisesApprovalOnlyForWhatTheReadOnlyCheckDoesNotPass() {
        #expect(!AIPanelView.consentMessage.contains("always need"))
        #expect(AIPanelView.consentMessage.contains("can't tell are read-only"))
    }

    @Test func noLongerClaimsRowDataStaysLocal() {
        #expect(!AIPanelView.consentMessage.contains("never sent"))
        #expect(!AIPanelView.consentMessage.contains("only after you approve"))
    }

    /// BerryDB's AI service forwards each request to model providers it does
    /// not operate. `read_current_tab` and `get_open_tabs` hand the assistant
    /// the open editors' SQL, and `get_slow_queries` and `simulate_impact`
    /// hand it SQL from the connection's history, all without a prompt.
    @Test func disclosesThirdPartyProvidersAndQueryHistory() {
        let message = AIPanelView.consentMessage
        #expect(message.contains("third-party AI model providers"))
        #expect(message.contains("Anthropic, DeepSeek and OpenRouter"))
        #expect(message.contains("SQL in your open editor tabs"))
        #expect(message.contains("SQL of recent queries on this connection from query history"))
        #expect(message.contains("how often they ran"))
    }

    /// `get_schema` in its mode `ddl` returns the whole definition of a table
    /// or a view.
    @Test(arguments: [
        "names of tables, views and columns", "column types with the values an ENUM lists", "default values", "generated columns", "check conditions",
        "partitions, sequences", "row security policies", "comments", "SQL of views, rules and triggers", "counts for tables and indexes",
    ])
    func namesWhatADefinitionHolds(_ part: String) {
        #expect(AIPanelView.consentMessage.contains(part))
    }

    /// `read_current_tab` reads a tab of any kind.
    @Test(arguments: [
        "open tabs", "filters", "errors", "query plans", "columns and row counts", "diagrams with their titles and notes", "table designs",
        "schema history", "insights", "saved queries", "artifacts, backups and files to import", "column names in those files and the table they go to",
        "database users and their rights", "each session: its number, user, database, state and progress", "how long it has run", "what it waits for",
        "which sessions block it", "its statement without the values",
    ])
    func namesWhatATabHolds(_ part: String) {
        #expect(AIPanelView.consentMessage.contains(part))
    }

    /// A question about an error, `get_ui_state`, `search_conversation`,
    /// `get_artifact`, `load_skill` and the tools of other servers.
    @Test(arguments: [
        "the conversation so far", "database type and version", "titles of your tabs",
        "recently did with tabs, sessions and CSV imports, with the file name, the table, the number of rows and how each ended",
        "saved artifacts with their results", "skills you installed", "MCP servers you turned on",
    ])
    func namesWhatTheOtherToolsReturn(_ part: String) {
        #expect(AIPanelView.consentMessage.contains(part))
    }

    /// The same switch holds back the sample rows and the rows of a tab.
    @Test func namesTheSwitchForRows() {
        #expect(AIPanelView.consentMessage.contains("only if you turn on “Allow sending sample rows”"))
        #expect(!QueryToolExecutor.Options().allowSampleRows)
    }

    /// Version 1 was accepted for a text that named neither the model
    /// providers nor query history, and version 2 for one that named table
    /// and column names and the SQL of editors only.
    @Test func anAcceptanceOfTheTextWithoutTheseDisclosuresIsAskedAgain() {
        #expect(AIPanelController.consentVersion > 2)
    }

    @Test func isTranslatedForEveryShippedLanguage() throws {
        for paragraph in [AIPanelView.onDeviceConsent] + AIPanelView.consentParagraphs {
            #expect(localized(paragraph, in: "en") == paragraph)
            let vietnamese = try #require(localized(paragraph, in: "vi"), "vi.lproj has no entry for \(paragraph)")
            #expect(vietnamese != paragraph)
            #expect(vietnamese.contains("100") == paragraph.contains("100"))
        }
    }

    /// The names of the switches are those of the settings, in each language.
    @Test func namesTheSwitchesAsTheSettingsDo() throws {
        for name in ["Auto-run safe SELECTs", "Allow sending sample rows"] {
            let paragraph = try #require(AIPanelView.consentParagraphs.first { $0.contains("“\(name)”") })
            let label = try #require(localized(name, in: "vi")), text = try #require(localized(paragraph, in: "vi"))
            #expect(text.contains("“\(label)”"))
        }
    }
}
