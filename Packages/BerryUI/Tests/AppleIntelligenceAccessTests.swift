import BerryAI
import BerryCore
import BerryDriverKit
import BerryDriverSQLite
import BerryLicense
import Foundation
import Observation
import Testing
import os

@testable import BerryStore
@testable import BerryUI

/// follow-up: a Mac with Apple Intelligence available can use AI
/// without a paid trial/license (on-device inference costs BerryDB nothing).
/// The risk this guards against: that bypass must only ever unlock the local
/// path — it must never let a device with no real license reach the metered
/// backend, through *any* branch (`prepareSend`'s normal send, its edit
/// branch, or the on-device toggle being off).
///
/// `AppleIntelligenceAccess` itself is a plain UserDefaults flag — cleared
/// before/after each test so runs don't leak state into each other or into
/// a developer's real defaults.
/// Serialized: `AppleIntelligenceAccess`/`"berry.ai.onDevice"` are both
/// shared `UserDefaults.standard` state — concurrent tests in this suite
/// stomp on each other's grant/revoke otherwise.
@MainActor
@Suite("Apple Intelligence access bypass", .serialized)
struct AppleIntelligenceAccessTests {
    private func withCleanGrant(_ body: () throws -> Void) rethrows {
        AppleIntelligenceAccess.revoke()
        defer { AppleIntelligenceAccess.revoke() }
        try body()
    }

    private func withCleanGrant(_ body: () async throws -> Void) async rethrows {
        AppleIntelligenceAccess.revoke()
        defer { AppleIntelligenceAccess.revoke() }
        try await body()
    }

    // MARK: - AppleIntelligenceAccess (pure local state)

    @Test func startsUngranted() {
        withCleanGrant {
            #expect(AppleIntelligenceAccess.isGranted == false)
        }
    }

    @Test func grantingNeedsNoAddress() {
        withCleanGrant {
            AppleIntelligenceAccess.grant()
            #expect(AppleIntelligenceAccess.isGranted)
            #expect(UserDefaults.standard.string(forKey: AppleIntelligenceAccess.addressKey) == nil)
        }
    }

    @Test func anAddressKeptByAnEarlierVersionStillGrants() {
        withCleanGrant {
            UserDefaults.standard.set("dev@example.com", forKey: AppleIntelligenceAccess.addressKey)
            #expect(AppleIntelligenceAccess.isGranted)
            AppleIntelligenceAccess.revoke()
            #expect(!AppleIntelligenceAccess.isGranted)
            #expect(UserDefaults.standard.string(forKey: AppleIntelligenceAccess.addressKey) == nil)
        }
    }

    @Test func revokeClearsTheGrant() {
        withCleanGrant {
            AppleIntelligenceAccess.grant()
            AppleIntelligenceAccess.revoke()
            #expect(AppleIntelligenceAccess.isGranted == false)
        }
    }

    @Test func aViewLearnsOfTheGrantAndOfItsEnd() {
        withCleanGrant {
            #expect(isTold { AppleIntelligenceAccess.grant() })
            #expect(isTold { AppleIntelligenceAccess.revoke() })
        }
    }

    /// Whether a view that shows the access is drawn again after `change`.
    private func isTold(of change: () -> Void) -> Bool {
        let told = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = AppleIntelligenceAccess.isGranted } onChange: { told.withLock { $0 = true } }
        change()
        return told.withLock { $0 }
    }

    // MARK: - AIPanelController.appleIntelligenceGranted

    private func makeController() throws -> AIPanelController {
        let client = LicenseClient(baseURL: URL(string: "https://example.invalid")!)
        let license = LicenseManager(client: client)
        return AIPanelController(
            license: license, backendURL: URL(string: "https://example.invalid")!,
            store: try BerryStore(path: ":memory:")
        )
    }

    @Test func noAccessWithoutAGrantEvenWhenAppleIntelligenceIsAvailable() throws {
        try withCleanGrant {
            let controller = try makeController()
            // A fresh LicenseManager starts at `.none` (nothing persisted) —
            // exactly the "never activated" state this bypass exists for.
            #expect(controller.appleIntelligenceGranted == false)
        }
    }

    @Test func accessOnceGrantedTracksLiveAppleIntelligenceAvailability() throws {
        try withCleanGrant {
            let controller = try makeController()
            AppleIntelligenceAccess.grant()
            // This machine's real on-device availability, not a mock — the
            // same ground truth `AppleFoundationProvider.isAvailable()`
 // itself reports elsewhere in this suite (smoke test).
            #expect(controller.appleIntelligenceGranted == AppleFoundationProvider.isAvailable())
        }
    }

    // MARK: - prepareSend() must never leak into the metered backend

    private func makeSQLiteSession() async throws -> Session {
        DriverRegistry.register(SQLiteDriver.self)
        let path = NSTemporaryDirectory() + "berrydb-ai-gate-\(UUID().uuidString).sqlite"
        FileManager.default.createFile(atPath: path, contents: nil)
        return try await ConnectionManager().open(.sqlite(path: path))
    }

    private func makeLicense() -> LicenseManager {
        LicenseManager(client: LicenseClient(baseURL: URL(string: "https://example.invalid")!))
    }

    /// A controller bound to a real (but license-less) connection, with
    /// consent given unless `consent` is false — the only way `availability`
    /// can still reach `.ready` from here is the Apple Intelligence bypass,
    /// since `license.status` stays `.none` throughout (no request ever
    /// succeeds against `example.invalid`). The on-device model counts as
    /// available, so these tests run the same on a Mac without Apple
    /// Intelligence, which includes the CI runners.
    private func makeBoundController(
        license: LicenseManager? = nil, consent: Bool = true, store: BerryStore? = nil
    ) async throws -> AIPanelController {
        let controller = AIPanelController(
            license: license ?? makeLicense(), backendURL: URL(string: "https://example.invalid")!,
            store: try store ?? BerryStore(path: ":memory:")
        )
        controller.onDeviceModelAvailable = { true }
        controller.useOfflineAccount()
        let session = try await makeSQLiteSession()
        controller.bind(session: session, catalog: nil, objects: [], profileID: nil)
        if consent { controller.giveConsentAndEnable() }
        return controller
    }

    /// Runs `body` with the on-device toggle set to `on`, then restores it.
    private func withOnDeviceToggle(_ on: Bool, _ body: () async throws -> Void) async rethrows {
        let previous = UserDefaults.standard.bool(forKey: "berry.ai.onDevice")
        UserDefaults.standard.set(on, forKey: "berry.ai.onDevice")
        defer { UserDefaults.standard.set(previous, forKey: "berry.ai.onDevice") }
        try await body()
    }

    @Test func withNoGrantSendingStaysBlocked() async throws {
        try await withCleanGrant {
            let controller = try await makeBoundController()
            #expect(controller.availability == .unlicensed)
            controller.draft = "hello"
            #expect(controller.prepareSend() == nil)
        }
    }

    @Test func bypassGrantedRoutesToLocalNeverBackend() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            let controller = try await makeBoundController()
            #expect(controller.availability == .ready)

            controller.draft = "hello"
            let prepared = try #require(controller.prepareSend())
            guard case .local = prepared else {
                Issue.record("bypass-only access must never route to the backend, got \(prepared)")
                return
            }
        }
    }

    /// Sending with the on-device toggle off once returned `nil` from
    /// `prepareSend()`, and the message vanished with no bubble and no error.
    /// It must show like any other send, with a reply that says why it went
    /// nowhere.
    ///
    /// It must not start a trial either. The grant's email was captured for
    /// on-device access and is documented as never leaving the Mac; using it
    /// to start a cloud trial posted it to the license server on an ordinary
    /// send that never mentioned a trial. A trial starts only from the
    /// License sheet's trial button.
    @Test func togglingOnDeviceOffBlocksSendingWithoutStartingATrial() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            try await withOnDeviceToggle(false) {
                let license = makeLicense()
                let controller = try await makeBoundController(license: license)
                #expect(controller.availability == .ready, "the panel/settings menu must stay reachable so the toggle can be turned back on")
                controller.draft = "hello"
                let prepared = try #require(controller.prepareSend(), "must not silently discard the message")
                guard case .handled = prepared else {
                    Issue.record("expected .handled (shown, sent nowhere), got \(prepared)")
                    return
                }
                await controller.send(prepared)

                #expect(controller.transcript.count == 2, "the user's message and a reply must both appear")
                #expect(controller.transcript.first?.text == "hello")
                #expect(controller.transcript.last?.text == L("On-device AI is off, and there's no trial or license for cloud AI. Turn on-device back on above, or add a trial, license, or credit in License settings to use cloud AI instead."))
                #expect(license.lastError == nil, "no trial request may have been attempted")
                #expect(license.status == .none)
            }
        }
    }

    /// Nothing is sent, so the message does not say that the values were.
    @Test func aQuestionAboutAnErrorGoesNowhereWithoutCloudAccess() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            try await withOnDeviceToggle(false) {
                let controller = try await makeBoundController()
                #expect(controller.sendRoute == .noCloudAccess)
                let failure = QueryFailure(message: "no such column: nmae")
                let query = FailedQuery(
                    id: 1, tab: EditorDocument(title: "One"), statement: "SELECT nmae, 'Ann'", language: .sql(.sqlite), engine: "SQLite",
                    failure: failure, names: { ([], []) }
                )
                let place = try #require(controller.destination()), question = await query.question()
                await controller.ask(.explain, about: query, question: question, includingValues: true, to: place)

                let text = try #require(await question.content(.explain)?.text)
                #expect(controller.transcript.map(\.text) == [text, LicenseWording.noCloudAccessInPanel()])
                #expect(controller.fix == nil)
            }
        }
    }

    @Test func reenablingTheToggleRestoresSending() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            let previousToggle = UserDefaults.standard.bool(forKey: "berry.ai.onDevice")
            UserDefaults.standard.set(false, forKey: "berry.ai.onDevice")
            defer { UserDefaults.standard.set(previousToggle, forKey: "berry.ai.onDevice") }
            let controller = try await makeBoundController()
            #expect(controller.availability == .ready)
            controller.draft = "hello"
            let blocked = try #require(controller.prepareSend())
            guard case .handled = blocked else {
                Issue.record("expected .handled while the toggle is off, got \(blocked)")
                return
            }

            UserDefaults.standard.set(true, forKey: "berry.ai.onDevice")
            controller.draft = "hello"
            let prepared = try #require(controller.prepareSend())
            guard case .local = prepared else {
                Issue.record("expected local, got \(prepared)")
                return
            }
        }
    }

    /// Editing has no on-device implementation at all (v1 scope), so
    /// bypass-only access can never fulfil it — same "must still show the
    /// bubble, never vanish silently" requirement as the plain-send case
    /// above applies here too.
    @Test func editingAMessageIsBlockedButStillShowsTheBubble() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            let controller = try await makeBoundController()
            controller.draft = "edited text"
            controller.editingMessageID = UUID() // no such message exists — prepareEdit would fail anyway
            let prepared = try #require(controller.prepareSend())
            guard case .handled = prepared else {
                Issue.record("expected .handled (blocked-but-shown), got \(prepared)")
                return
            }
            #expect(controller.transcript.count == 2)
            #expect(controller.transcript.first?.text == "edited text")
        }
    }

    /// With a license and the on-device model preferred, an edit would re-run
    /// the conversation on BerryDB's AI service, its on-device messages
    /// included, although the toggle still reads on-device. It is blocked
    /// with a message instead, like an edit without a license.
    @Test func editingWhileOnDeviceIsPreferredSendsNothing() async throws {
        try await withCleanGrant {
            try await withOnDeviceToggle(true) {
                let controller = try await makeBoundController()
                controller.licenseStatus = { .trial(daysLeft: 5) }
                controller.makeOnDeviceProvider = { ScriptedOnDeviceModel(reply: "Two tables.") }
                #expect(controller.availability == .ready)
                controller.draft = "what tables?"
                let first = try #require(controller.prepareSend())
                await controller.send(first)
                let messageID = try #require(controller.transcript.first?.messageID)

                controller.editingMessageID = messageID
                controller.draft = "what views?"
                let edit = try #require(controller.prepareSend(), "must not silently discard the edit")
                guard case .handled = edit else {
                    Issue.record("expected .handled (shown, sent nowhere), got \(edit)")
                    return
                }
                #expect(!controller.isStreaming)
                #expect(controller.transcript.last?.text == L("Editing uses cloud AI. Turn off the on-device model in AI settings to edit this message."))
            }
        }
    }

    /// macOS can turn Apple Intelligence off while the setting stays on. The
    /// message stays here, and the answer says what to do.
    @Test func aModelThatCannotRunNowSendsNothingToTheBackend() async throws {
        try await withCleanGrant {
            let controller = try await makeBoundController()
            controller.licenseStatus = { .trial(daysLeft: 5) }
            controller.prefersOnDeviceModel = { true }
            controller.onDeviceModelAvailable = { false }
            controller.draft = "what tables?"
            let prepared = try #require(controller.prepareSend())
            guard case .handled = prepared else {
                Issue.record("expected .handled (shown, sent nowhere), got \(prepared)")
                return
            }
            #expect(!controller.isStreaming)
            #expect(controller.transcript.map(\.role) == [.user, .assistant])
            #expect(controller.transcript.last?.text.isEmpty == false)
            #expect(controller.draft == "what tables?", "it need not be typed again")
            _ = controller.prepareSend()
            #expect(controller.transcript.count == 2, "one Return can come from the field and from the button")
        }
    }

    /// System Settings help only where Apple Intelligence is merely off.
    @Test func theAnswerSaysWhatKeepsTheModelFromRunning() async throws {
        try await withCleanGrant {
            var said: Set<String> = []
            for readiness in [AppleFoundationProvider.Readiness.turnedOff, .notReady, .unsupported] {
                let controller = try await makeBoundController()
                controller.licenseStatus = { .trial(daysLeft: 5) }
                controller.prefersOnDeviceModel = { true }
                controller.onDeviceModelAvailable = { false }
                controller.onDeviceModelReadiness = { readiness }
                controller.draft = "what tables?"
                _ = controller.prepareSend()
                let answer = try #require(controller.transcript.last?.text)
                #expect(answer == AIPanelController.answer(whileModelIs: readiness))
                said.insert(answer)
            }
            #expect(said.count == 3)
        }
    }

    /// Guard for the test above: with the on-device model turned off, a
    /// licensed user's edit still goes to the backend.
    @Test func editingWithALicenseOnTheCloudRouteGoesToTheBackend() async throws {
        try await withCleanGrant {
            try await withOnDeviceToggle(true) {
                let controller = try await makeBoundController()
                controller.licenseStatus = { .trial(daysLeft: 5) }
                controller.makeOnDeviceProvider = { ScriptedOnDeviceModel(reply: "Two tables.") }
                controller.draft = "what tables?"
                await controller.send(try #require(controller.prepareSend()))
                let messageID = try #require(controller.transcript.first?.messageID)

                UserDefaults.standard.set(false, forKey: "berry.ai.onDevice")
                controller.editingMessageID = messageID
                controller.draft = "what views?"
                let edit = try #require(controller.prepareSend())
                guard case .backend = edit else {
                    Issue.record("expected .backend, got \(edit)")
                    return
                }
            }
        }
    }

    /// An edit is refused when the message is gone or the store does not take
    /// the change. What was typed goes back to the composer.
    @Test func aRefusedEditKeepsWhatWasTyped() async throws {
        try await withCleanGrant {
            try await withOnDeviceToggle(false) {
                let controller = try await makeBoundController()
                controller.licenseStatus = { .trial(daysLeft: 5) }
                let messageID = UUID()
                controller.editingMessageID = messageID
                controller.draft = "what views?"

                #expect(controller.prepareSend() == nil)
                #expect(controller.draft == "what views?")
                #expect(controller.editingMessageID == messageID)
            }
        }
    }

    /// The panel says so until they are saved, also after a new connection
    /// replaced the session they were said in.
    @Test func unsavedMessagesOutliveTheirSession() async throws {
        try await withCleanGrant {
            try await withOnDeviceToggle(true) {
                AppleIntelligenceAccess.grant()
                let store = try BerryStore(path: ":memory:")
                let controller = try await makeBoundController(store: store)
                controller.makeOnDeviceProvider = { ScriptedOnDeviceModel(reply: "Two tables.") }
                @MainActor func send(_ text: String) async throws {
                    controller.draft = text
                    await controller.send(try #require(controller.prepareSend()))
                }
                try await store.write { try $0.execute(sql: """
                    CREATE TRIGGER refuse BEFORE INSERT ON ai_thread BEGIN SELECT RAISE(ABORT, 'disk full'); END
                    """) }
                try await send("what tables?")
                #expect(controller.hasUnsavedMessages)

                controller.bind(session: try await makeSQLiteSession(), catalog: nil, objects: [], profileID: nil)
                controller.giveConsentAndEnable()
                #expect(controller.hasUnsavedMessages)
                try await store.write { try $0.execute(sql: "DROP TRIGGER refuse") }
                try await send("what views?")

                #expect(!controller.hasUnsavedMessages)
                #expect(Set(try store.aiThreads(dialect: "sqlite").map(\.title)) == ["what tables?", "what views?"])
            }
        }
    }

    /// A cloud turn that failed offline is retried when connectivity returns.
    /// The panel lets that happen only while the route is still the backend.
    @Test func networkRetryIsAllowedOnlyWhileTheRouteIsTheBackend() async throws {
        try await withCleanGrant {
            try await withOnDeviceToggle(true) {
                let controller = try await makeBoundController()
                controller.licenseStatus = { .trial(daysLeft: 5) }
                let allowsRetry = try #require(controller.aiSession?.allowsNetworkRetry)
                #expect(!allowsRetry(), "the on-device model is preferred")

                UserDefaults.standard.set(false, forKey: "berry.ai.onDevice")
                #expect(allowsRetry(), "a licensed cloud route")

                controller.enabledForConnection = false
                #expect(!allowsRetry(), "AI is off for the connection")
            }
        }
    }

    // MARK: - The command palette's "Ask AI" passes the same gate as a send

    // A palette query that reaches the network waits on `example.invalid`
    // until the system gives up, so the time limit turns a query that should
    // never have been sent into a failure instead of a stalled run.

    private struct ScriptedOnDeviceModel: LocalCompletionProvider {
        let reply: String
        var failure: LocalModelFailure?
        static func isAvailable() -> Bool { true }
        func stream(_ request: LocalRequest, runTool: @escaping LocalToolRunner) -> AsyncThrowingStream<LocalPiece, Error> {
            AsyncThrowingStream { $0.yield(.text(reply)); $0.finish(throwing: failure) }
        }
    }

    @Test(.timeLimit(.minutes(5))) func paletteWithNoConnectionOpensThePanelInsteadOfSending() async throws {
        let controller = try makeController()
        #expect(await controller.routeCommandPaletteQuery("show slow queries") == .gateClosed(.noConnection))
    }

    @Test(.timeLimit(.minutes(5))) func paletteWithoutLicenseOrAccessOpensThePanel() async throws {
        try await withCleanGrant {
            let controller = try await makeBoundController()
            #expect(await controller.routeCommandPaletteQuery("show slow queries") == .gateClosed(.unlicensed))
        }
    }

    @Test(.timeLimit(.minutes(5))) func paletteAsksForConsentLikeThePanel() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            let controller = try await makeBoundController(consent: false)
            #expect(await controller.routeCommandPaletteQuery("show slow queries") == .gateClosed(.needsConsent))
        }
    }

    @Test(.timeLimit(.minutes(5))) func paletteRespectsAIBeingOffForTheConnection() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            let controller = try await makeBoundController()
            controller.enabledForConnection = false
            #expect(await controller.routeCommandPaletteQuery("show slow queries") == .gateClosed(.disabledForConnection))
        }
    }

    @Test(.timeLimit(.minutes(5)), arguments: ["", "The slowest"])
    func paletteSaysWhyTheOnDeviceModelStopped(after written: String) async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            try await withOnDeviceToggle(true) {
                let controller = try await makeBoundController()
                controller.makeOnDeviceProvider = { ScriptedOnDeviceModel(reply: written, failure: .declined) }
                let reason = AIPanelView.displayError(for: LocalModelFailure.declined.code)
                let expected = written.isEmpty ? reason : written + "\n\n" + reason
                #expect(await controller.routeCommandPaletteQuery("show slow queries") == .reply(expected))
            }
        }
    }

    @Test(.timeLimit(.minutes(5))) func paletteUsesTheOnDeviceModelWhenItIsPreferred() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            try await withOnDeviceToggle(true) {
                let controller = try await makeBoundController()
                controller.makeOnDeviceProvider = { ScriptedOnDeviceModel(reply: "Nothing to open for that.") }
                #expect(await controller.routeCommandPaletteQuery("show slow queries") == .reply("Nothing to open for that."))
            }
        }
    }

    @Test(.timeLimit(.minutes(5))) func paletteWithOnDeviceOffAndNoLicenseSendsNothing() async throws {
        try await withCleanGrant {
            AppleIntelligenceAccess.grant()
            try await withOnDeviceToggle(false) {
                let license = makeLicense()
                let controller = try await makeBoundController(license: license)
                let outcome = await controller.routeCommandPaletteQuery("show slow queries")
                #expect(outcome == .reply(L("On-device AI is off, and there's no trial or license for cloud AI. Turn on-device back on in AI settings, or add a trial, license, or credit in License settings.")))
                #expect(license.lastError == nil, "no trial request may have been attempted")
            }
        }
    }
}
