import BerryAI
import BerryCore
import SwiftUI

/// The per-connection AI panel. A right-hand
/// inspector column: chat transcript, streaming reply, inline SQL approval
/// the switches, and token usage. All safety lives in
/// the controller + BerryAI — this is presentation only.
struct AIPanelView: View {
    static let minimumWidth: CGFloat = 300

    @Bindable var controller: AIPanelController
    /// Opens the license sheet from the unlicensed / quota-exceeded state.
    var onUpgrade: () -> Void
    var onClose: (() -> Void)? = nil
 /// On-device model opt-in. Read by AIPanelController.send() too.
    @AppStorage(AppPreference.usesOnDeviceModel) private var useOnDeviceModel = false
 /// the user's chosen AI model ("{provider_id}/{model_id}"), or
    /// empty to let the server pick its own default role; read directly by
    /// `AIClient` via `AIPanelController.bind()`.
    @AppStorage("berry.ai.model") private var selectedModel = ""
 /// Past-conversations sidebar overlaid on the body, under the header.
    @State private var showHistory = false
 /// Restored when a stream finishes — otherwise the composer loses
    /// keyboard focus and the next message needs an extra click to type.
    @FocusState private var promptFieldFocused: Bool
    /// Selection state for the "/" command dropdown — view-local like
    /// `promptFieldFocused` above, not session state (see the design spec).
    @State private var selectedCommandIndex = 0
    @State private var commandPaletteDismissed = false
 /// Selection state for the `@{...}` mention dropdown
 /// — same shape as the "/" state above, kept separate
    /// since the two triggers/palettes are otherwise unrelated.
    @State private var selectedMentionIndex = 0
    @State private var mentionPaletteDismissed = false
    @State private var clarificationAnswer = ""
    /// What is typed into an approval card that asks for a name.
    @State private var approvalTypedName = ""
    /// How much of the text of the card has been in view.
    @State private var textReview: TextReview?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let note = controller.databaseNote?() { AssistantDatabaseNote(text: note) }
            ZStack {
                content
                if showHistory {
                    AIHistorySidebarView(controller: controller, isPresented: $showHistory)
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .frame(minWidth: Self.minimumWidth)
        .background(.background)
        .onDisappear { controller.panelClosed() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles").accessibilityHidden(true)
                .font(.callout)
                .foregroundStyle(.tint)
            Text(verbatim: "BerryDB Assistant")
                .font(.subheadline.weight(.semibold))
            Spacer()
            if controller.availability == .ready {
                historyToggle
                Button {
                    Task { await controller.newChat() }
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(.borderless)
                .focusEffectDisabled()
                .disabled(!controller.canLeaveThread)
                .help(L("New chat"))
                .accessibilityLabel(L("New chat"))
                settingsMenu
            }
            if let onClose {
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                }
                .buttonStyle(.borderless)
                .help(L("Close"))
                .accessibilityLabel(L("Close"))
            }
        }
 .frame(height: 30) // compact, aligned inspector header
        .padding(.horizontal, 12)
        .background(.bar)
    }

 /// Toggles the past-conversations sidebar. Refreshes the list each
    /// time it opens so recent chats show up.
    private var historyToggle: some View {
        Button {
            withAnimation(.easeOut(duration: 0.2)) { showHistory.toggle() }
            if showHistory { Task { await controller.refreshThreads() } }
        } label: {
            Image(systemName: showHistory ? "xmark" : "clock.arrow.circlepath")
        }
        .buttonStyle(.borderless)
        .focusEffectDisabled()
        .disabled(!controller.canLeaveThread)
        .iconName(L("Conversation history"))
        .accessibilityAddTraits(showHistory ? .isSelected : [])
    }

    private var settingsMenu: some View {
        Menu {
 // On-device model — only offered when Apple Intelligence is
            // ready on this Mac; runs the chat locally, no backend/network.
            // Once on, it can be turned off without it as well.
            if useOnDeviceModel || AppleFoundationProvider.isAvailable() {
                Toggle(L("Use on-device model (Apple Intelligence)"), isOn: $useOnDeviceModel)
                Divider()
            }
            Toggle(L("Auto-run safe SELECTs"), isOn: $controller.autoApproveSelects)
            Toggle(L("Allow sending sample rows"), isOn: $controller.allowSampleRows)
            Divider()
 // AI Database Coach — explain-level register,
            // a global preference (not per-connection).
            ExplanationLevelPicker()
            if !controller.mcpAllowlist.isEmpty {
                Divider()
                Menu(L("MCP servers")) {
                    ForEach(controller.mcpAllowlist, id: \.id) { server in
                        Toggle(server.name, isOn: Binding(
                            get: { controller.enabledMCPServers.contains(server.id) },
                            set: { controller.setMCPServer(server.id, enabled: $0) }
                        ))
                    }
                }
            }
            Divider()
            Button(L("Turn AI off for this connection")) {
                controller.enabledForConnection = false
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel(L("AI settings"))
    }

    @ViewBuilder
    private var content: some View {
        switch controller.availability {
        case .noConnection:
            unavailable(
                L("No connection"),
                systemImage: "bolt.horizontal.circle",
                message: L("Connect to a database to use the AI assistant.")
            )
        case .unlicensed:
            unlicensed
        case .disabledForConnection:
            disabledForConnection
        case .needsConsent:
            consent
        case .ready:
            chat
        }
    }

    // MARK: - Gates

    private var unlicensed: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles").accessibilityHidden(true).font(.largeTitle).foregroundStyle(.tint)
            Text(LicenseWording.aiGateTitle()).font(.headline)
            Text(L("Start a free trial to use the AI assistant. After it, the assistant uses pay-as-you-go AI credit."))
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(L("Get started"), action: onUpgrade).buttonStyle(.borderedProminent)
        }
        .padding(24).frame(maxHeight: .infinity)
    }

    private var disabledForConnection: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles.slash").accessibilityHidden(true).font(.largeTitle).foregroundStyle(.secondary)
            Text(L("AI is off for this connection")).font(.headline)
            if let note = controller.settingsNote {
                Text(note)
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else if controller.isProduction {
                Text(L("This connection is labelled production, so AI is off by default."))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button(L("Turn AI on…")) { controller.enabledForConnection = true }
                .buttonStyle(.bordered)
        }
        .padding(24).frame(maxHeight: .infinity)
    }

    /// What the consent screen says leaves the Mac, a paragraph each. It has
    /// to match what the tools do, so a tool that returns something else needs
    /// a word here and a new `AIPanelController.consentVersion`. Without a
    /// prompt, `get_schema` returns definitions in its mode `ddl` and names in
    /// the others, `get_stats` counts of the server, `read_current_tab` what
    /// any open tab holds, `get_open_tabs` the text of the editors,
    /// `get_ui_state` titles and the last actions, `get_slow_queries` the SQL,
    /// duration and row count of the slowest successful queries in the
    /// connection's recent history, `simulate_impact` SQL of the history with
    /// how often each statement ran, and `get_artifact` a saved query with
    /// the rows the assistant got for it. Read-only queries run without one
    /// unless "Auto-run safe SELECTs" is off, and each returns up to 100 rows.
    /// The named providers are the ones the AI service is configured with in
    /// production. Statics so that a test can hold the text to those
    /// defaults; each is also the key of its translation.
    static let consentParagraphs = [
        "The assistant sends your questions, the conversation so far, the database type and version and what it reads to BerryDB's AI service, which passes each request to third-party AI model providers, such as Anthropic, DeepSeek and OpenRouter, to generate the answer.",
        "It reads your schema: the names of tables, views and columns, column types with the values an ENUM lists, default values, generated columns, keys, indexes, check conditions, partitions, sequences, row security policies with the roles they name, comments, the SQL of views, rules and triggers, and the server's counts for tables and indexes, such as rows and scans.",
        "It reads what your open tabs show: the SQL in your open editor tabs and other queries, filters, errors, query plans, columns and row counts, diagrams with their titles and notes, table designs, schema history, insights, saved queries, the names of artifacts, backups and files to import, the column names in those files and the table they go to, and database users and their rights. Of the server's activity it reads each session: its number, user, database, state and progress, how long it has run, what it waits for, which sessions block it, and its statement without the values.",
        "It also reads the titles of your tabs and what you recently did with tabs, sessions and CSV imports, with the file name, the table, the number of rows and how each ended, the SQL of recent queries on this connection from query history, with details such as their duration, row count or how often they ran, saved artifacts with their results, the skills you installed, and what the MCP servers you turned on answer.",
        "By default it may run read-only queries without asking, and it sees up to 100 rows of each query it runs. To approve every query first, turn off “Auto-run safe SELECTs” in AI settings. Statements it can't tell are read-only need your approval.",
        "Sample rows, and the rows that are open in a tab, are sent only if you turn on “Allow sending sample rows”.",
    ]
    /// Shown above them on a Mac whose access is that of the on-device model.
    static let onDeviceConsent = "With the on-device model, the answers are made on this Mac and nothing is sent. The text below is about BerryDB's AI service, which this Mac uses only after you sign in."
    static let consentMessage = consentParagraphs.joined(separator: "\n\n")

    private var consentText: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach((controller.appleIntelligenceGranted ? [Self.onDeviceConsent] : []) + Self.consentParagraphs, id: \.self) { paragraph in
                Text(L(String.LocalizationValue(paragraph))).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var consent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(L("Before you start"), systemImage: "hand.raised")
                .font(.headline)
            // In a low window the text scrolls and the button stays in reach.
            ViewThatFits(in: .vertical) {
                consentText
                ScrollView { consentText }
            }
            .layoutPriority(1)
            Toggle(isOn: $controller.allowSampleRows) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Allow sending sample rows"))
                    Text(L("The assistant then also reads rows of your tables and open tabs, up to 100 at a time. You can change this later in AI settings."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Link(L("Privacy Policy"), destination: BerryLinks.privacyPolicy)
                .font(.caption)
            if controller.isProduction {
                Label(L("This is a production connection — review every statement carefully."), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button(L("I understand — enable AI")) {
                controller.giveConsentAndEnable()
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(20).frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: - Chat

    /// True while a card is showing above the composer. See the Send button's
    /// own `.keyboardShortcut` below for why this matters.
    private var hasCompetingReturnShortcutCard: Bool {
        controller.pendingApproval != nil
            || controller.pendingMCPApproval != nil
            || controller.pendingReportDraft != nil
            || controller.pendingClarification != nil
            || controller.pendingReport != nil
            || controller.confirmedReportDraft != nil
    }

    private var chat: some View {
        VStack(spacing: 0) {
            transcript
            if let approval = controller.pendingApproval {
                Divider()
                approvalCard(approval).id(approval.id)
            } else if let mcp = controller.pendingMCPApproval {
                Divider()
                mcpApprovalCard(mcp).id(mcp.id)
            } else if let reportDraft = controller.pendingReportDraft {
                Divider()
                reportDraftCard(reportDraft)
            } else if let clarification = controller.pendingClarification {
                Divider()
                clarificationCard(clarification)
            } else if let report = controller.pendingReport {
                Divider()
                reportCard(report)
            } else if let confirmed = controller.confirmedReportDraft {
                Divider()
                confirmedReportCard(confirmed)
            } else if case .submitted = controller.reportSubmissionState {
                Divider()
                reportSubmittedBar
            } else if case let .failed(failure) = controller.reportSubmissionState {
                // The 403 paths drop the confirmed card with it, so the reason
                // it vanished has to be said somewhere (Task 12).
                Divider()
                errorBar(reportSubmissionFailureMessage(failure))
            } else if controller.requiresClientUpdate {
                Divider()
                errorBar(L("Update BerryDB to continue using AI."))
            } else if let key = controller.capabilityErrorLocalizationKey {
                Divider()
                errorBar(localizedCapabilityError(key))
            } else if let key = controller.controlDeliveryErrorLocalizationKey {
                Divider()
                errorBar(localizedControlDeliveryError(key))
            } else if let error = controller.lastError {
                Divider()
                errorBar(error)
            } else if !controller.mcpServersWithRejectedTools.isEmpty {
                // The turn itself succeeds without these tools, so without
                // this bar a server's toggle stays checked while the model
                // never sees its tools.
                Divider()
                errorBar(String(
                    format: L("The AI service did not accept the tools of %@, so the assistant cannot use them."),
                    controller.mcpServersWithRejectedTools.map(\.name).joined(separator: ", ")
                ))
            } else if controller.balance?.verified == false, controller.balance?.isExhausted == true {
                // An unconfirmed device sees no paid balance, so the empty
                // balance below would wrongly ask for more credit.
                Divider()
                errorBar(AISession.signInRequiredCode)
            } else if controller.balance?.isExhausted == true {
                // Surfaced proactively (not just after a failed submit) so the
                // user isn't left guessing why Send is disabled. Passes the
                // same raw code `errorBar` maps from a failed send, so the
                // message/CTA are identical either way.
                Divider()
                errorBar(controller.balance?.tokenQuota != nil ? "quota_exceeded" : "insufficient_credit")
            }
            if let fix = controller.fix {
                Divider()
                FixCard(fix: fix) { controller.finishFix(using: $0 ? fix : nil) }
            }
            // Beside the bars above, not one of them: it stays true while
            // they come and go.
            if controller.hasUnsavedMessages {
                Divider()
                Label(
                    L("Your latest messages are not saved yet. BerryDB tries again when you send the next one; if you quit first, they may be lost."),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption).foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            if controller.showsOnDeviceNote {
                Divider()
                HStack(alignment: .top, spacing: 8) {
                    Label(
                        L("Messages answered on this Mac stay here. Cloud AI does not get them, so repeat what it needs to know."),
                        systemImage: "desktopcomputer"
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button(action: controller.closeOnDeviceNote) {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                    }
                    .buttonStyle(.borderless)
                    .help(L("Close"))
                    .accessibilityLabel(L("Close"))
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            Divider()
            composer
            balanceFooter
        }
    }

    /// Scroll-follow anchor id kept pinned to the bottom of the transcript.
    private static let scrollBottomID = "ai-transcript-bottom"
    /// Whether the bottom anchor is currently within the visible viewport —
    /// the standard macOS 14-compatible stand-in for a real scroll-offset API
    /// (`onScrollGeometryChange` needs macOS 15). Set by the anchor's own
    /// `onAppear`/`onDisappear`: true while the user is at/near the bottom
    /// (including right after we've auto-scrolled them there), false the
    /// moment they scroll it out of view to read something earlier. Streamed
    /// text should only yank the view down while this is true — a user who
    /// scrolled up must not get dragged back to the bottom mid-read.
    @State private var isPinnedToBottom = true
    /// Captured from `ScrollViewReader` so `send()` can scroll directly and
    /// synchronously the instant a message is submitted, instead of relying
    /// on a reactive `onChange` + `DispatchQueue.main.async(after:)` that
    /// races against whatever else SwiftUI is doing on the main thread —
    /// reported live as the transcript not scrolling to the new turns for
    /// multiple seconds after submitting in a longer conversation.
    @State private var scrollProxy: ScrollViewProxy?
    /// Captured from `ScrollViewTracker` so `send()` can cancel any
    /// in-progress/residual scroll tracking on an explicit submit — see
    /// `ScrollViewTracker.Coordinator.forceScrollToBottom()`.
    @State private var scrollCoordinator: ScrollViewTracker.Coordinator?
    @State private var scrollThrottle = TranscriptScrollThrottleBox()

    /// Total streamed length — grows as the answer, plan, work steps, and any
    /// sub-agents stream, plus the turn count, so auto-scroll fires on every
    /// kind of update.
    ///
    /// Deliberately excludes the reasoning trace. This is recomputed on every
    /// single token, and summing `reasoningSteps` made that O(total trace
    /// length) per token — the same quadratic cost that made the panel lag
 /// behind the stream. The trace is no longer
    /// rendered either (see `TurnWorkSummary`), so it cannot move the content
    /// height and has nothing to scroll to. `workSteps` is summed by count,
    /// not by narration length, for the same reason: a step's arrival is what
    /// matters, and one bounded sentence cannot grow without bound.
    private var scrollSignal: Int {
        guard let session = controller.aiSession else { return 0 }
        let last = session.transcript.last
        return Self.scrollSignalValue(
            turnCount: session.transcript.count,
            // `.utf8.count`, not `.count`: `String.count` walks the string to
            // find grapheme cluster boundaries, O(current length) — and this
            // property re-evaluates on every token, so that was quadratic in
            // the answer's own length. `.utf8.count` reads the native UTF-8
            // buffer's byte count directly, O(1) — the exact value doesn't
            // matter, only that it changes when the text does.
            answerLength: last?.text.utf8.count ?? 0,
            planLength: last?.plan.utf8.count ?? 0,
            workStepCount: last?.workSteps.count ?? 0,
            subAgentCount: session.subThreads.count,
            subAgentTextLength: 0,
            isToolRunning: controller.runningTool != nil
        )
    }

    /// The pure part of `scrollSignal`, extracted so its cost shape is testable.
    ///
    /// `subAgentTextLength` is accepted and deliberately IGNORED. Summing it was
    /// O(total sub-agent text) on every token — the same shape as the
    /// reasoning-trace sum removed earlier, which is what made the client fall
 /// 14s behind the backend. `subAgentCount` covers what
    /// this signal actually needs: a sub-agent appearing changes the content
    /// height enough to re-anchor, and its own text growing does not need to move
    /// the scroll on every character.
    ///
    /// `answerLength` IS included, because the bubble grows as the answer streams
    /// and the anchor genuinely has to follow it. That is one `String.count` on
    /// one turn, not a fold over a collection.
    static func scrollSignalValue(
        turnCount: Int,
        answerLength: Int,
        planLength: Int,
        workStepCount: Int,
        subAgentCount: Int,
        subAgentTextLength: Int,
        isToolRunning: Bool
    ) -> Int {
        _ = subAgentTextLength
        return turnCount
            + answerLength
            + planLength
            + workStepCount
            + subAgentCount
            + (isToolRunning ? 1 : 0)
    }

    /// Whether a turn should present the streaming indicator.
    ///
    /// Extracted from `body` so it can be tested: inline, the condition was
    /// unreachable, and it had a bug nothing could catch — it also required
    /// `runningTool == nil`, which suppressed the indicator for the whole
    /// duration of every tool call. The assumption was that the separate
    /// "Running <tool>…" row covered that, but it does not cover a turn whose
    /// first action is a tool call: no answer text and no settled working block
    /// yet, so the panel showed nothing at all while the turn was plainly
    /// working, causing the panel to appear completely unresponsive.
    ///
    /// A running tool is now irrelevant here. `TurnView` picks the right signal
    /// for the phase — typing indicator before anything arrives, the working
    /// block's live timer once it exists, the answer text once that streams.
    static func isTurnStreaming(sessionIsStreaming: Bool, isLastTurn: Bool) -> Bool {
        sessionIsStreaming && isLastTurn
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    let currentTranscript = controller.aiSession?.transcript ?? []
                    let runningTool = controller.runningTool
                    let siblingIDsByMessage = controller.aiSession?.siblingIDsByMessage ?? [:]
                    if currentTranscript.isEmpty {
                        Text(L("Ask about your schema, or ask the assistant to write a query."))
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 40)
                    }
                    ForEach(currentTranscript) { turn in
                        turnView(for: turn, in: currentTranscript, siblingIDsByMessage: siblingIDsByMessage)
                            .equatable()
 // Nest each turn's sub-agents right under it.
                        ForEach(controller.aiSession?.subThreads(for: turn.id) ?? []) { sub in
                            subAgentCard(sub)
                        }
                    }
                    if let tool = runningTool {
                        Label(L("Running \(tool)…"), systemImage: "gearshape.2")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    // Anchor we keep pinned to the bottom as content streams in
                    Color.clear.frame(height: 1).id(Self.scrollBottomID)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .background(ScrollViewTracker(
                    isPinnedToBottom: $isPinnedToBottom,
                    onCoordinatorReady: { coordinator in
                        scrollCoordinator = coordinator
                        // Streamed growth during the gesture was not
                        // followed, so a gesture that ends near the bottom
                        // closes the gap once.
                        coordinator.onLiveScrollEndedNearBottom = {
                            proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
                        }
                    }
                ))
            }
            .onAppear {
                scrollProxy = proxy
 // A queued message getting its own bubble once the
                // previous turn finishes is the same "new turn just
                // appeared" moment as an explicit send — see
                // `scrollToBottomImmediately`'s doc comment.
                controller.onTurnAdmitted = { scrollToBottomImmediately(reason: "queued message drained") }
            }
            // One signal covers streamed text, the plan pass, reasoning stream,
            // and sub-agents, so this fires on every streamed token.
            // Gated on `isPinnedToBottom`: once the user scrolls up to read
            // something earlier, streamed tokens must not yank them back down.
            .onChange(of: scrollSignal) {
                guard canAutoScroll else { return }
                followStream(proxy)
            }
            // Opening another conversation replaces the transcript, but the
            // scroll view keeps its old offset, which can sit in estimated
            // space past the new content: blank until something else forced
            // a layout. A conversation always opens at its newest message,
            // whatever its turn count, without the animated scroll a send
            // uses: animating across a whole other conversation is noise.
            .onChange(of: controller.aiSession?.threadSwitchID) { _, switchID in
                DiagnosticLog.default.event("scroll: thread switched resetting isPinnedToBottom", detail: "wasAlready=\(isPinnedToBottom)")
                // Settled messages of the previous conversation would only
                // take room from the one now shown.
                MarkdownRenderCache.removeAll()
                scrollCoordinator?.forceScrollToBottom()
                isPinnedToBottom = true
                proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
                settleAtBottomAfterThreadSwitch(proxy, switchID: switchID)
            }
            // The reparse that ends a stream runs when `isStreaming` turns
            // false, after the last throttled scroll may already have fired,
            // and a closing mermaid fence turns a code block into a diagram
            // then. One more scroll lands on that final layout.
            .onChange(of: controller.aiSession?.isStreaming) { _, streaming in
                guard streaming == false else { return }
                scrollToBottomIfStillFollowing(proxy, after: .milliseconds(150))
            }
            // Submitting a prompt appends two turns at once (the user's and an
            // empty assistant placeholder), and the panel has to land on them.
            // `scrollSignal` does move — `transcript.count` grows — but a single
            // `main.async` hop fires before the new rows have been laid out, so it
            // scrolls to where the bottom USED to be. The count is watched
            // separately with a post-layout hop, rather than delaying every
            // streamed token by the same amount.
            .onChange(of: controller.aiSession?.transcript.count) { _, newCount in
                // Diagnostic-only, chasing a live report that submitting a
                // prompt doesn't scroll to the new turns — no behavior
                // change. Read `/tmp/berrydb-diagnostics.log` (or
                // `berrydb-diagnostics-tests.log` under test) after
                // reproducing.
                DiagnosticLog.default.event(
                    "scroll: transcript.count changed",
                    detail: "count=\(newCount ?? -1) isPinnedToBottom=\(isPinnedToBottom)"
                )
                guard canAutoScroll else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    DiagnosticLog.default.event("scroll: scrollTo(bottom) fired from transcript.count")
                    proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
                }
            }
            // Expanding or collapsing a working block, or a mermaid diagram
            // reaching its rendered height, changes the content height without
            // changing any text, so nothing in `scrollSignal` moves and the
            // panel kept the old offset — leaving the newest content off
            // screen. The views own that state privately, so they report the
            // change up instead.
            .onChange(of: controller.workingBlockLayoutGeneration) {
                guard canAutoScroll else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
                }
            }
            // When user scrolls back down to the bottom, isPinnedToBottom flips
            // to true -> jump to bottom and resume auto-scrolling. During a
            // live gesture the jump waits for the gesture to end; see
            // `onLiveScrollEndedNearBottom` above.
            .onChange(of: isPinnedToBottom) { _, pinned in
                guard pinned, canAutoScroll else { return }
                DispatchQueue.main.async {
                    proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
                }
            }
            // When thinking stream completes and response text starts arriving,
            // TurnWorkSummary collapses. Scroll to bottom after the collapse layout pass.
            .onChange(of: controller.aiSession?.transcript.last?.text.isEmpty) {
                guard canAutoScroll else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var canAutoScroll: Bool {
        TranscriptScrollThrottle.shouldAutoScroll(
            isPinnedToBottom: isPinnedToBottom,
            isUserScrolling: scrollCoordinator?.isUserScrolling == true
        )
    }

    /// Scrolls to the bottom once `delay` has passed, if the view is still
    /// pinned and no scroll gesture is in progress by then.
    private func scrollToBottomIfStillFollowing(_ proxy: ScrollViewProxy, after delay: Duration) {
        let pinned = $isPinnedToBottom
        let coordinator = scrollCoordinator
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard TranscriptScrollThrottle.shouldAutoScroll(
                isPinnedToBottom: pinned.wrappedValue,
                isUserScrolling: coordinator?.isUserScrolling == true
            ) else { return }
            proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
        }
    }

    /// Delays after a thread switch at which the bottom is scrolled to again.
    /// One fixed 0.05 s retry can run before a long conversation's rows have
    /// been laid out (the same race `scrollToBottomImmediately` describes),
    /// so later attempts follow; each is a no-op once the view is at the
    /// bottom.
    private static let threadSwitchSettleDelays: [Duration] = [
        .milliseconds(50), .milliseconds(150), .milliseconds(350),
    ]

    /// Stops early once another conversation is opened or the reader takes
    /// over with a scroll gesture.
    private func settleAtBottomAfterThreadSwitch(_ proxy: ScrollViewProxy, switchID: UUID?) {
        let pinned = $isPinnedToBottom
        let coordinator = scrollCoordinator
        let session = controller.aiSession
        Task { @MainActor in
            var elapsed = Duration.zero
            for delay in Self.threadSwitchSettleDelays {
                try? await Task.sleep(for: delay - elapsed)
                elapsed = delay
                guard session?.threadSwitchID == switchID,
                      TranscriptScrollThrottle.shouldAutoScroll(
                          isPinnedToBottom: pinned.wrappedValue,
                          isUserScrolling: coordinator?.isUserScrolling == true
                      )
                else { return }
                proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
            }
        }
    }

    /// Follows streamed content to the bottom through `scrollThrottle`. The
    /// trailing scroll re-checks the pin and the gesture when it fires,
    /// since either can change during the wait.
    private func followStream(_ proxy: ScrollViewProxy) {
        let box = scrollThrottle
        switch box.throttle.request(at: ProcessInfo.processInfo.systemUptime) {
        case .now:
            DispatchQueue.main.async {
                proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
            }
        case let .after(delay):
            let pinned = $isPinnedToBottom
            let coordinator = scrollCoordinator
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                box.throttle.trailingScrollFired(at: ProcessInfo.processInfo.systemUptime)
                guard TranscriptScrollThrottle.shouldAutoScroll(
                    isPinnedToBottom: pinned.wrappedValue,
                    isUserScrolling: coordinator?.isUserScrolling == true
                ) else { return }
                proxy.scrollTo(Self.scrollBottomID, anchor: .bottom)
            }
        case .alreadyScheduled:
            break
        }
    }

 // MARK: - Sub-agent

    private func subAgentCard(_ sub: SubAgentTranscript) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(L("Sub-agent"), systemImage: "arrow.triangle.branch")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            if !sub.tools.isEmpty {
                Text(sub.tools.joined(separator: " · "))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text(sub.text.isEmpty ? " " : sub.text)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(BerryTheme.bento.opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(BerryTheme.accent.opacity(0.3)))
        .padding(.leading, 16)
    }

 // MARK: - Inline approval

    /// The Run All Safe button's help, also its localization key. A static
    /// so a test can hold it to the rule the button applies.
    static let runAllSafeHelp = "Run this and every other read-only statement in this turn without asking again. Other statements still need your approval."

    private func approvalCard(_ approval: AIPanelController.PendingApproval) -> some View {
        // Off until the name matches, so a typo is corrected in the card; the
        // write gate compares the text again.
        let isApprovable = approval.expectedTypedName.map { $0 == approvalTypedName } ?? true
        let approve = {
            controller.resolveApproval(true, typed: approval.expectedTypedName == nil ? nil : approvalTypedName)
        }
        return VStack(alignment: .leading, spacing: 8) {
            WindowEnvironmentBadge()
            Label(approval.title(), systemImage: approval.planOnly ? "text.magnifyingglass" : "play.rectangle")
                .font(.subheadline.weight(.semibold))
            if let place = controller.approvalPlace {
                Text(verbatim: place).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let note = dangerNote(approval.warnedLevel) {
                Label(note, systemImage: approval.isDangerous ? "exclamationmark.triangle.fill" : "pencil")
                    .font(.caption).foregroundStyle(approval.isDangerous ? Color.orange : Color.secondary)
            }
            if let line = approval.planOnlyMessage() {
                Label(line, systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let reason = approval.notAutoRunMessage {
                Label(reason, systemImage: "lock.open")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ApprovalText(text: approval.sql, details: approval.details) { textReview = TextReview(card: approval.id, isSeen: $0) }
                // The next card can ask about the same text.
                .id(approval.id)
            unreadNote(for: approval.id)
            if let name = approval.expectedTypedName {
                TextField(L("Type “\(name)” to confirm."), text: $approvalTypedName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if isApprovable { approve() } }
            }
            HStack {
                Spacer()
                CardButton(L("Deny")) { controller.resolveApproval(false) }
                    .keyboardShortcut(.cancelAction)
                // Offered only on a statement proven read-only (e.g. a batch
                // of SELECTs prompting one by one); writes, DDL and
                // multi-statement text never get this shortcut.
                if approval.offersRunAllSafe {
                    CardButton(L("Run All Safe")) {
                        controller.resolveApproval(true, trustRemainingSafeThisTurn: true)
                    }
                    .help(L(String.LocalizationValue(Self.runAllSafeHelp)))
                }
                CardButton(approval.planOnly ? L("Explain") : approval.isDangerous ? L("Run anyway") : L("Run"), action: approve)
                    .buttonStyle(.borderedProminent)
                    .tint(approval.isDangerous ? .red : .accentColor)
                    .disabled(!isApprovable)
            }
        }
        // A card is one statement: text typed for the previous one must
        // not carry over to the next.
        .onAppear { approvalTypedName = "" }
        .bentoCard()
        // The buttons work at any time.
        .modifier(ReturnInCard(
            title: approval.title(), hint: isUnread(approval.id) ? Self.unreadHint : nil,
            isEnabled: isApprovable && isSeen(approval.id), action: approve
        ))
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.bottom, BerryTheme.Space.sm)
    }

    /// How far the text of a card has been in view.
    private struct TextReview: Equatable {
        let card: UUID
        let isSeen: Bool
    }

    private func isSeen(_ card: UUID) -> Bool { textReview == TextReview(card: card, isSeen: true) }
    private func isUnread(_ card: UUID) -> Bool { textReview == TextReview(card: card, isSeen: false) }

    private static var unreadHint: String {
        L("More text follows. Return works once it was scrolled to its end; the buttons work at any time.")
    }

    /// Why Return waits, under a text that is not all in view.
    @ViewBuilder
    private func unreadNote(for card: UUID) -> some View {
        if isUnread(card) {
            Label(Self.unreadHint, systemImage: "arrow.down.right.circle")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func mcpApprovalCard(_ approval: AIPanelController.PendingMCPApproval) -> some View {
        let title = L("An MCP server wants to run a tool")
        return VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: "shippingbox")
                .font(.subheadline.weight(.semibold))
            Text(verbatim: "\(approval.serverID) · \(approval.toolName)")
                .font(.caption).foregroundStyle(.secondary)
            ApprovalText(text: approval.argumentsJSON) { textReview = TextReview(card: approval.id, isSeen: $0) }
                .id(approval.id)
            unreadNote(for: approval.id)
            HStack {
                Spacer()
                CardButton(L("Deny")) { controller.resolveMCPApproval(false) }
                    .keyboardShortcut(.cancelAction)
                CardButton(L("Trust server")) { controller.resolveMCPApproval(true, trustServer: true) }
                CardButton(L("Run")) { controller.resolveMCPApproval(true) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .bentoCard()
        .modifier(ReturnInCard(
            title: title, hint: isUnread(approval.id) ? Self.unreadHint : nil, isEnabled: isSeen(approval.id)
        ) { controller.resolveMCPApproval(true) })
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.bottom, BerryTheme.Space.sm)
    }

    /// Task 4.1's pre-refinement consent card: shown the moment `/report` is
    /// typed, before any network call. `report.description`/text stays on
    /// this device unless the user consents — the post-hoc `reportCard`
    /// below (once the agent has actually drafted a report) is a separate,
    /// already-existing step.
    private func reportDraftCard(_ draft: AISession.PendingReportDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("Refine this report with AI?"), systemImage: "exclamationmark.bubble")
                .font(.subheadline.weight(.semibold))
            Text(L("BerryDB will send this text to the AI service to turn it into a clear report. It's processed transiently for refinement only — nothing is stored on the server until you approve the final report."))
                .font(.caption)
                .foregroundStyle(.secondary)
            ApprovalText(text: draft.text)
            Toggle(L("Attach recent conversation for context"), isOn: Binding(
                get: { draft.attachContext },
                set: { controller.updateReportDraftAttachContext($0) }
            ))
            .font(.caption)
            HStack {
                Spacer()
                Button(L("Cancel")) {
                    controller.resolveReportDraft(confirmed: false, attachContext: draft.attachContext)
                }
                .keyboardShortcut(.cancelAction)
                Button(L("Refine with AI")) {
                    controller.resolveReportDraft(confirmed: true, attachContext: draft.attachContext)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .bentoCard()
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.bottom, BerryTheme.Space.sm)
    }

    /// The agent's canonical draft, reviewed and — since Task 11 — editable
    /// before confirming. Confirming sends exactly this text's digest and
    /// mints a `report_ready_token`; it does not submit the report (that's
    /// gated on the token in Task 12), so the label says "Confirm", not "Send".
    private func reportCard(_ report: AISession.PendingReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("Review this report"), systemImage: "exclamationmark.bubble")
                .font(.subheadline.weight(.semibold))
            TextEditor(text: Binding(
                get: { report.description },
                set: { controller.updateReportDescription($0) }
            ))
            .font(.system(.callout, design: .monospaced))
            .scrollContentBackground(.hidden)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .frame(maxHeight: 120)
            .disabled(controller.isInteractionResolving)
            Toggle(L("Attach recent conversation for context"), isOn: Binding(
                get: { report.attachContext },
                set: { controller.updateReportAttachContext($0) }
            ))
            .font(.caption)
            .disabled(controller.isInteractionResolving)
            if report.attachContext {
                reportContextScope
            }
            HStack {
                Spacer()
                Button(L("Cancel")) {
                    controller.resolveReport(confirmed: false, attachContext: report.attachContext)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(controller.isInteractionResolving)
                Button(L("Confirm Report")) {
                    controller.resolveReport(confirmed: true, attachContext: report.attachContext)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.isInteractionResolving || !canConfirmReport(report))
            }
        }
        .bentoCard()
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.bottom, BerryTheme.Space.sm)
        // The scope has to exist before it can be reviewed, and it has to be
        // reviewed before it can be consented to (Task 12).
        .task(id: report.attachContext) {
            guard report.attachContext else { return }
            controller.prepareReportContextSummary()
        }
    }

    /// Confirming with context attached is only possible once the summary
    /// that context consists of has actually been fetched and shown — the
    /// confirmation binds those exact bytes.
    private func canConfirmReport(_ report: AISession.PendingReport) -> Bool {
        !report.attachContext || controller.reportContextSummary != nil
    }

    /// What "attach recent conversation" actually means, in the words that
    /// will be submitted. Model-authored text, so never routed through `L()`.
    @ViewBuilder
    private var reportContextScope: some View {
        if let summary = controller.reportContextSummary {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("This summary will be attached:"))
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    Text(summary)
                        .font(.caption)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .frame(maxHeight: 90)
            }
        } else if controller.reportContextSummaryUnavailable {
            Label(
                L("Couldn't prepare the conversation summary. Try again, or send the report without it."),
                systemImage: "exclamationmark.triangle"
            )
            .font(.caption).foregroundStyle(.secondary)
        } else {
            Label(L("Preparing the conversation summary…"), systemImage: "clock")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The confirmed draft (Task 11): still editable, showing whether its
    /// `report_ready_token` currently matches what's displayed. Editing the
    /// text or the attach-context choice invalidates the token immediately
    /// (recomputed live — see `AISession.reportReadyToken`). Submitting
    /// (Task 12) is a deliberate action here and only here — becoming ready
    /// never sends anything by itself.
    private func confirmedReportCard(_ draft: AISession.ConfirmedReportDraft) -> some View {
        let isReady = controller.reportReadyToken != nil
        let isSubmitting = controller.reportSubmissionState == .submitting
        return VStack(alignment: .leading, spacing: 8) {
            Label(
                isReady ? L("Report ready to send") : L("Report changed since it was confirmed"),
                systemImage: isReady ? "checkmark.seal" : "exclamationmark.triangle"
            )
            .font(.subheadline.weight(.semibold))
            TextEditor(text: Binding(
                get: { draft.text },
                set: { controller.updateConfirmedReportDraftText($0) }
            ))
            .font(.system(.callout, design: .monospaced))
            .scrollContentBackground(.hidden)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .frame(maxHeight: 120)
            .disabled(isSubmitting)
            Toggle(L("Attach recent conversation for context"), isOn: Binding(
                get: { draft.includeContext },
                set: { controller.updateConfirmedReportDraftAttachContext($0) }
            ))
            .font(.caption)
            .disabled(isSubmitting)
            if draft.includeContext, let summary = draft.conversationSummary {
                // Exactly the bytes that were consented to, still on show
                // right up to the moment they are sent.
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("This summary will be attached:"))
                        .font(.caption).foregroundStyle(.secondary)
                    ScrollView {
                        Text(summary)
                            .font(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    .frame(maxHeight: 90)
                }
            }
            if case let .failed(failure) = controller.reportSubmissionState {
                Label(reportSubmissionFailureMessage(failure), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L("Dismiss")) {
                    controller.dismissConfirmedReportDraft()
                }
                .disabled(isSubmitting)
                Button(isSubmitting ? L("Sending…") : L("Send Report")) {
                    controller.submitConfirmedReport()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isReady || isSubmitting)
            }
        }
        .bentoCard()
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.bottom, BerryTheme.Space.sm)
    }

    /// The submitted acknowledgement (Task 12). Shown once the confirmed card
    /// is gone, so the flow visibly ends somewhere instead of the card just
    /// disappearing.
    private var reportSubmittedBar: some View {
        HStack {
            Label(L("Report sent."), systemImage: "checkmark.seal")
                .font(.caption)
            Spacer()
            Button(L("Dismiss")) { controller.dismissConfirmedReportDraft() }
                .buttonStyle(.plain)
                .font(.caption)
        }
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.vertical, BerryTheme.Space.sm)
    }

    /// Bounded, local wording for every refusal `/v1/agent/report` can
    /// answer with. Backend refusal bodies are never rendered verbatim.
    private func reportSubmissionFailureMessage(
        _ failure: AISession.ReportSubmissionFailure
    ) -> String {
        switch failure {
        case .reviewExpired:
            return L("Your review of this report expired. Please confirm it again.")
        case .notReady:
            return L("This report is no longer ready to send. Please confirm it again.")
        case .alreadySubmitted:
            return L("This report was already sent.")
        case .tooLarge:
            return L("This report is too large to send. Shorten it and try again.")
        case .unavailable:
            return L("Couldn't reach the AI service. Try sending again.")
        case .notAuthorized:
            return L("Your session has expired or is not authorized (401).")
        case .clientError:
            return L("BerryDB couldn't send this report.")
        }
    }

    private func clarificationCard(_ clarification: AISession.PendingClarification) -> some View {
        let isBlank = { clarificationAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let answer = {
            guard !isBlank() else { return }
            let text = clarificationAnswer
            clarificationAnswer = ""
            controller.resolveClarification(.answer(text))
        }
        return VStack(alignment: .leading, spacing: 8) {
            Label(L("Clarification needed"), systemImage: "questionmark.bubble")
                .font(.subheadline.weight(.semibold))
            Text(clarification.question)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let reason = clarification.reason, !reason.isEmpty {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !clarification.choices.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(clarification.choices, id: \.self) { choice in
                            Button(choice) {
                                clarificationAnswer = ""
                                controller.resolveClarification(.answer(choice))
                            }
                            .buttonStyle(.bordered)
                            .disabled(controller.isInteractionResolving)
                        }
                    }
                }
            }
            if clarification.allowFreeText {
                TextField(L("Your answer"), text: $clarificationAnswer)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(answer)
                    .disabled(controller.isInteractionResolving)
            }
            HStack {
                Button(L("Cancel")) {
                    clarificationAnswer = ""
                    controller.resolveClarification(
                        .cancel(displayText: L("Cancel"))
                    )
                }
                .keyboardShortcut(.cancelAction)
                .disabled(controller.isInteractionResolving)
                Button(L("Decline")) {
                    clarificationAnswer = ""
                    controller.resolveClarification(.decline(displayText: L("Decline")))
                }
                .disabled(controller.isInteractionResolving)
                Spacer()
                if clarification.allowFreeText {
                    Button(L("Answer"), action: answer)
                        .buttonStyle(.borderedProminent)
                        .disabled(controller.isInteractionResolving || isBlank())
                }
            }
        }
        .bentoCard()
        .padding(.horizontal, BerryTheme.Space.md)
        .padding(.bottom, BerryTheme.Space.sm)
    }

    /// The text shown for `error`, a session error that is either a sentence
    /// or one of the codes BerryAI hands over for translation. `bundle`
    /// holds the translations; tests pass a single language's.
    static func displayError(for error: String, bundle: Bundle = berryModuleBundle) -> String {
        if let status = AISession.serverUnavailableStatus(in: error) {
            return String(
                localized: "The AI Server is temporarily unavailable (HTTP \(status)). Please try again in a moment.",
                bundle: bundle
            )
        }
        if let status = AISession.unexpectedStatus(in: error) {
            return String(localized: "AI Server returned an unexpected status (HTTP \(status)).", bundle: bundle)
        }
        if let text = serviceRequestErrorText(error, bundle: bundle) { return text }
        return switch error {
        case AISession.streamLimitCode:
            String(
                localized: "The AI service sent more at once than BerryDB takes, so BerryDB stopped reading the answer. Please ask again.",
                bundle: bundle
            )
        case AISession.emptyAnswerCode:
            String(localized: "The assistant ended without an answer. Please ask again.", bundle: bundle)
        case AISession.answerCutCode:
            String(localized: "The answer reached its length limit and stops here. Ask the assistant to go on.", bundle: bundle)
        case LocalModelFailure.tooLong.code:
            String(
                localized: "This is more than the on-device model can hold at once. Ask about fewer tables, or start a new chat.",
                bundle: bundle
            )
        case LocalModelFailure.declined.code:
            String(localized: "The on-device model declined to answer this. Try other words.", bundle: bundle)
        case LocalModelFailure.language.code:
            String(localized: "The on-device model does not know this language yet.", bundle: bundle)
        case LocalModelFailure.noAnswer.code:
            String(localized: "The on-device model didn't return an answer.", bundle: bundle)
        case LocalModelFailure.unavailable.code:
            String(localized: "This Mac cannot run the on-device model.", bundle: bundle)
        case "agent_step_limit", LocalModelFailure.tooManySteps.code:
            String(localized: "The assistant reached its tool-step limit. Try a more specific request.", bundle: bundle)
        case "invalid_interaction_contract":
            String(localized: "The AI interaction could not be verified.", bundle: bundle)
        case "insufficient_credit":
            String(localized: "Your AI credit balance is empty.", bundle: bundle)
        case "quota_exceeded":
            String(localized: "Your AI allowance is used up. Add AI credit to keep using AI.", bundle: bundle)
        case "trial_reactivation_required":
            String(
                localized: "Your trial predates email-based usage tracking. Sign out and start a new trial to keep using AI.",
                bundle: bundle
            )
        case AISession.signInRequiredCode:
            String(localized: "Confirm your email with a sign-in code to use AI on this Mac.", bundle: bundle)
        default:
            error
        }
    }

    private func errorBar(_ error: String) -> some View {
        let displayError = Self.displayError(for: error)
        return HStack(spacing: 8) {
            Label(displayError, systemImage: "xmark.octagon.fill")
                .font(.caption).foregroundStyle(.red)
            Spacer()
            CopyButton(text: displayError, help: L("Copy error"))
            if error == "insufficient_credit" {
                Button(L("Add Credit"), action: onUpgrade).controlSize(.small)
            } else if error == AISession.signInRequiredCode {
                Button(L("Sign In…")) {
                    Task { await controller.requestSignIn() }
                    onUpgrade()
                }
                .controlSize(.small)
            } else if error == "trial_reactivation_required" {
                Button(LicenseWording.openSheetButton(), action: onUpgrade).controlSize(.small)
            } else if error.localizedCaseInsensitiveContains("quota") {
                Button(L("Add Credit"), action: onUpgrade).controlSize(.small)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func localizedCapabilityError(_ key: String) -> String {
        switch key {
        case "The local AI capability set is invalid.":
            return L("The local AI capability set is invalid.")
        case "An AI capability is not available.":
            return L("An AI capability is not available.")
        case "Update BerryDB to continue using AI.":
            return L("Update BerryDB to continue using AI.")
        case "The assistant's tools changed while it was answering. Send your message again.":
            return L("The assistant's tools changed while it was answering. Send your message again.")
        default:
            return L("AI capability negotiation failed.")
        }
    }

    private func localizedControlDeliveryError(_ key: String) -> String {
        switch key {
        case "Your response may have been received, so BerryDB will not send it again automatically.":
            return L("Your response may have been received, so BerryDB will not send it again automatically.")
        case "This AI request expired. Ask the agent to try again.":
            return L("This AI request expired. Ask the agent to try again.")
        case "The saved AI request could not be restored safely.":
            return L("The saved AI request could not be restored safely.")
        default:
            return L("The result may have been received, so BerryDB stopped safely instead of sending it twice.")
        }
    }

    // MARK: - Composer + quota

    private var isCommandPaletteShowing: Bool {
        controller.commandQuery != nil && !commandPaletteDismissed && !controller.matchingCommands.isEmpty
    }

 /// mirrors `isCommandPaletteShowing`. In practice mutually
    /// exclusive with it — `commandQuery` requires the draft to *start* with
    /// "/" with no space anywhere yet, while typing "@{" past that point
    /// already means a space came first — but each check stands on its own
    /// rather than assuming the other's state.
    private var isMentionPaletteShowing: Bool {
        controller.artifactMentionQuery != nil && !mentionPaletteDismissed && !controller.matchingMentions.isEmpty
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isCommandPaletteShowing {
                CommandSuggestionsView(
                    commands: controller.matchingCommands,
                    selectedIndex: selectedCommandIndex,
                    onSelect: acceptCommand
                )
            }
            if isMentionPaletteShowing {
                ArtifactMentionSuggestionsView(
                    items: controller.matchingMentions,
                    selectedIndex: selectedMentionIndex,
                    onSelect: acceptMention
                )
            }
            editingMessageStrip
            queuedMessagesStrip
            HStack(alignment: .bottom, spacing: 8) {
                TextField(L("Ask the assistant…"), text: $controller.draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                    .onSubmit(send)
                    .focused($promptFieldFocused)
                    // Deliberately not disabled for a pending approval/
                    // interaction/exhausted quota: AISession.send already
                    // queues correctly in every one of those states (same as
                    // it does mid-stream, above) and shows the real error
                    // from the backend if a send genuinely can't proceed —
                    // pre-blocking the composer on a client-side guess about
                    // what might fail meant a stale or wrong guess could
                    // strand the user with no way to even attempt sending and
                    // no error to explain why.
                    .onChange(of: controller.isStreaming) { _, isStreaming in
                        // Only steal focus back if it isn't already here — forcing
                        // it unconditionally (even when the field is already
                        // focused) re-triggers macOS's default "select all on
                        // focus" behavior, which can silently select-then-clobber
                        // whatever the user is already mid-typing for their next
                        // message the instant an earlier turn ends (especially
                        // disruptive when a turn fails almost immediately, e.g.
                        // an unreachable backend, since this can then fire
                        // repeatedly in quick succession).
                        if !isStreaming, !promptFieldFocused { promptFieldFocused = true }
                    }
                if controller.isStreaming { stopButton }
                // Kept visible (not swapped for a ProgressView) while streaming:
                // AISession.send already queues a turn typed during an active
                // stream (shown in queuedMessagesStrip below, not as a
                // transcript bubble until it actually runs), running it the
                // moment the current one finishes — swapping this out for a
                // spinner removed the only way to trigger that except Enter,
                // making a click-to-send user think a new prompt couldn't be
                // sent until the reply finished. The transcript's own
                // TypingIndicator already carries the "still streaming" cue.
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(L("Send"))
                // Without this, a click while the composer TextField has focus
                // gets consumed resigning first responder instead of firing the
                // button — same quirk the other buttons in this file already
                // work around; this one was missing it (first click "does
                // nothing", second click actually sends).
                .focusEffectDisabled()
                // A second, independent path to the same send() as the
                // TextField's .onSubmit above — `axis: .vertical` TextFields
                // are documented to be inconsistent about firing onSubmit on
                // plain Return (it's the multi-line-growing mode, so some
                // platform/state combinations treat Return as a newline
                // instead), which read as "sometimes Enter just doesn't send".
                // A Button's .keyboardShortcut is a separate, well-established
                // AppKit-backed mechanism, so this closes the gap regardless
                // of which one macOS actually honors for a given keypress. Not
                // a double-send risk even if both fire for one Return: send()
                // clears the draft synchronously via prepareSend(), and a
                // second call finds an already-empty draft and no-ops
                // (AIPanelController.prepareSend()).
                // Safe alongside the command/mention palettes too — send()
                // itself redirects to acceptHighlightedCommand()/
                // acceptHighlightedMention() first when either is showing,
                // before this would ever reach the network.
                //
                // Only bound while no card is showing. An approval card and the
                // fields of the other cards take Return while they have the
                // keyboard, and it must not send the draft as well. The
                // TextField's .onSubmit above still covers Return in that
                // state; only the extra shortcut fallback is withheld.
                .keyboardShortcut(hasCompetingReturnShortcutCard ? nil : KeyboardShortcut(.return, modifiers: []))
                .disabled(controller.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(10)
        .onChange(of: controller.commandQuery) { _, _ in
            selectedCommandIndex = 0
            commandPaletteDismissed = false
        }
        .onChange(of: controller.artifactMentionQuery) { _, _ in
            selectedMentionIndex = 0
            mentionPaletteDismissed = false
        }
        .onKeyPress(.upArrow) { moveCommandSelection(by: -1) }
        .onKeyPress(.upArrow) { moveMentionSelection(by: -1) }
        .onKeyPress(.downArrow) { moveCommandSelection(by: 1) }
        .onKeyPress(.downArrow) { moveMentionSelection(by: 1) }
        .onKeyPress(.escape) { dismissCommandPalette() }
        .onKeyPress(.escape) { dismissMentionPalette() }
        .onKeyPress(.return) { acceptHighlightedCommand() }
        .onKeyPress(.return) { acceptHighlightedMention() }
    }

    /// Beside Send rather than in its place, because a message can be queued
    /// while the answer is still arriving.
    private var stopButton: some View {
        Button {
            controller.stopTurn()
        } label: {
            Image(systemName: "stop.circle.fill").font(.title2)
        }
        .buttonStyle(.borderless)
        .focusEffectDisabled()
        .keyboardShortcut(".", modifiers: .command)
        .help(L("Stop"))
        .accessibilityLabel(L("Stop"))
    }

 /// Shown above the composer while editing a past message instead
    /// of drafting a new one, so it's clear Send will replace that message
    /// rather than append a new turn.
    @ViewBuilder
    private var editingMessageStrip: some View {
        if controller.editingMessageID != nil {
            HStack(spacing: 4) {
                Label(L("Editing message"), systemImage: "pencil")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("Cancel")) {
                    controller.editingMessageID = nil
                    controller.draft = ""
                }
                .buttonStyle(.borderless)
                .focusEffectDisabled()
                .font(.caption)
            }
            .padding(.horizontal, 4)
        }
    }

    /// Messages typed while a turn/interaction was in flight — pinned above
    /// the input as a compact list, not as transcript bubbles, so the user
    /// can see something is waiting without it reading like it already sent.
    /// Each queued message is reduced to its first non-blank line so a long
    /// or multi-line prompt doesn't blow up this strip's height.
    @ViewBuilder
    private var queuedMessagesStrip: some View {
        let messages = controller.queuedMessages
        if !messages.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                // Enumerates `messages` itself (not a `compactMap`'d preview
                // list) so each row's index always matches what
                // `removeQueuedMessage(at:)` expects — a preview-only list
                // would drop indices for any (should-never-happen) blank
                // queued message and silently misalign the rest.
                ForEach(Array(messages.enumerated()), id: \.offset) { index, message in
                    if let preview = Self.queuedMessagePreview(message) {
                        HStack(spacing: 4) {
                            Label(preview, systemImage: "clock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Button {
                                controller.removeQueuedMessage(at: index)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .focusEffectDisabled()
                            .iconName(L("Remove from queue"), spoken: L("Remove from queue: \(preview)"))
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
        }
    }

    /// First non-blank, trimmed line of a queued message, or `nil` for a
    /// message that's entirely whitespace/blank lines (shouldn't normally
    /// happen — `AISession.send` already trims and rejects an empty
    /// message before queuing — but never render a blank strip row for one).
    private static func queuedMessagePreview(_ message: String) -> String? {
        for line in message.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Returns `.ignored` whenever the palette isn't showing, so plain
    /// arrow-key cursor movement / Escape / Enter-to-send in the composer
    /// are completely unaffected when the user isn't typing a "/" command.
    private func moveCommandSelection(by delta: Int) -> KeyPress.Result {
        guard isCommandPaletteShowing else { return .ignored }
        let count = controller.matchingCommands.count
        selectedCommandIndex = max(0, min(count - 1, selectedCommandIndex + delta))
        return .handled
    }

    private func dismissCommandPalette() -> KeyPress.Result {
        guard isCommandPaletteShowing else { return .ignored }
        commandPaletteDismissed = true
        return .handled
    }

    private func acceptHighlightedCommand() -> KeyPress.Result {
        guard isCommandPaletteShowing, selectedCommandIndex < controller.matchingCommands.count else { return .ignored }
        acceptCommand(controller.matchingCommands[selectedCommandIndex])
        return .handled
    }

    private func acceptCommand(_ command: ChatCommand) {
        controller.draft = "/\(command.name) "
        promptFieldFocused = true
    }

    private func moveMentionSelection(by delta: Int) -> KeyPress.Result {
        guard isMentionPaletteShowing else { return .ignored }
        let count = controller.matchingMentions.count
        selectedMentionIndex = max(0, min(count - 1, selectedMentionIndex + delta))
        return .handled
    }

    private func dismissMentionPalette() -> KeyPress.Result {
        guard isMentionPaletteShowing else { return .ignored }
        mentionPaletteDismissed = true
        return .handled
    }

    private func acceptHighlightedMention() -> KeyPress.Result {
        guard isMentionPaletteShowing, selectedMentionIndex < controller.matchingMentions.count else { return .ignored }
        acceptMention(controller.matchingMentions[selectedMentionIndex])
        return .handled
    }

    /// Replaces the trailing "@query" fragment (see
    /// `AIPanelController.artifactMentionQuery`) with the chosen item's
    /// mention text, leaving the rest of the draft untouched — unlike
    /// `acceptCommand`, which overwrites the whole draft (safe there only
    /// because a "/" command always starts at column 0). The inserted text
    /// is still bracketed (`@{Name}`), even though the trigger that opens
    /// the palette is just a bare "@" — the brackets give the model an
    /// unambiguous end to a multi-word name, sent as plain text exactly as
    /// it reads here: no hidden id token. `get_artifact`/`get_schema`/
    /// `search_schema` already let the model resolve a name it needs to act
    /// on, so a fragile resolve-at-send-time step (and the "what if it was
    /// renamed/deleted since" edge cases that come with it) isn't needed for
    /// this to be useful.
    private func acceptMention(_ item: ArtifactMentionItem) {
        guard let atIndex = controller.draft.range(of: "@", options: .backwards)?.lowerBound else { return }
        controller.draft.replaceSubrange(
            atIndex..<controller.draft.endIndex, with: "@{\(item.name)} "
        )
        promptFieldFocused = true
    }

    /// Always present while the panel is usable, so usage is never missing
    /// from the screen; `bind()` fetches the balance as soon as the session
    /// is built.
    @ViewBuilder
    private var balanceFooter: some View {
        Divider()
        AIUsageFooter(balance: controller.balance, selectedModel: $selectedModel)
            .equatable()
    }

 // plain methods (an explicitly-`TurnView`-typed builder, plus its
    // helpers) rather than constructing TurnView(...) with all its trailing
    // closures directly inside the transcript ForEach — inline there, it
    // pushed the call past what the type checker would resolve in reasonable
    // time (SwiftUI's "too many arguments/closures in one expression" trap);
    // a plain function with a concrete return type sidesteps it.
    private func turnView(
        for turn: AITurn, in currentTranscript: [AITurn], siblingIDsByMessage: [UUID: [UUID]]
    ) -> TurnView {
        TurnView(
            turn: turn,
            // Only the last turn can still be streaming; drives the
            // "thinking" indicator before the first token arrives.
            isStreaming: Self.isTurnStreaming(
                sessionIsStreaming: controller.aiSession?.isStreaming == true,
                isLastTurn: turn.id == currentTranscript.last?.id
            ),
            onOpenArtifact: { artifactID in controller.openArtifact?(artifactID) ?? .notFound },
            onOpenResult: { artifactID, version in controller.openResult?(artifactID, version) ?? .notFound },
            onOpenObject: { objectID in controller.openObject?(objectID) },
            links: controller.links(in: turn.id),
            onOpenLink: { link, origin in controller.openScreenItem?(link, origin) },
            onOpenTextInTab: { text in controller.openTextInTab?(text) },
            onOpenMermaidInTab: { source in controller.openMermaidInTab?(source) },
            onLayoutChange: { controller.noteWorkingBlockLayoutChange() },
 // edit reuses the exact composer pre-fill pattern
            // `/command`/`@mention` autocomplete already use elsewhere in
            // this file.
            canEditMessages: !controller.isTurnInProgress,
            siblingIDs: turn.messageID.flatMap { siblingIDsByMessage[$0] } ?? [],
            onEditMessage: beginEditingMessage,
            onSelectSibling: selectSibling,
            mentionCandidates: { query in controller.mentionCandidates?(query) ?? [] }
        )
    }

    /// Loads a past message back into the composer for editing — the same
    /// pre-fill pattern `/command`/`@mention` autocomplete already use.
    private func beginEditingMessage(_ messageID: UUID) {
        guard let turn = controller.aiSession?.transcript.first(where: { $0.messageID == messageID }) else { return }
        // Sent again it would be a message like any other, with tools.
        guard AskedQuestion(turn.text) == nil else { return }
        controller.editingMessageID = messageID
        controller.draft = turn.text
        promptFieldFocused = true
    }

    private func selectSibling(_ messageID: UUID) {
        Task { await controller.aiSession?.selectSibling(messageID: messageID) }
    }

    private func send() {
        if isCommandPaletteShowing {
            _ = acceptHighlightedCommand()
            return
        }
        if isMentionPaletteShowing {
            _ = acceptHighlightedMention()
            return
        }
        // prepareSend() runs synchronously, on this same MainActor call stack
        // (the button/onSubmit action), so both the draft clearing and the
        // user's own transcript bubble (via AISession.admitSend) show up the
        // instant Enter/Send fires — neither waits for a new Task to get a
        // turn on the MainActor, which a previous turn still streaming (a
        // state write per SSE delta) or any other MainActor work can hold up
        // unpredictably. Only the actual network dispatch needs the Task.
        guard let prepared = controller.prepareSend() else { return }
        // Sending is an explicit "I want to watch what happens next" signal —
        // resume auto-scroll even if the user had scrolled up to read
        // something earlier in this same conversation, same as most chat
        // apps. Otherwise a turn from before they scrolled up would leave
        // `isPinnedToBottom` false indefinitely, and the new turn/response
        // would stream in below the fold with no auto-scroll at all until
        // they happened to scroll back down manually.
        scrollToBottomImmediately(reason: "send()")
        Task(priority: .userInitiated) { await controller.send(prepared) }
    }

    /// Scrolls to the newest turn(s) directly and synchronously — called
    /// from `send()`, and from `controller.onTurnAdmitted` (wired below) for
 /// a queued message getting its own bubble once the previous
    /// turn finishes streaming. Both are "a new turn just appeared, watch
    /// what happens next" moments; neither should wait on the reactive
    /// `onChange(of: transcript.count)` + `DispatchQueue
    /// .main.asyncAfter(0.05)` path — that fixed delay races against
    /// whatever else SwiftUI is doing on the main thread for the rest of the
    /// same update cycle (laying out the new turn(s), plus everything
    /// already in a longer conversation), and lost badly enough in a live
    /// report to leave the transcript unscrolled for multiple seconds.
    ///
    /// Cancels any in-progress/residual scroll tracking first — reported
    /// live: a real (if brief/residual) scroll gesture caught mid-flight by
    /// `ScrollViewTracker` right around this call left `isUserScrolling`
    /// true for a bit longer, so `checkBottomState` re-unpinned the view
    /// again moments after this function's own scroll, undoing it. An
    /// explicit new turn overrides that unambiguously. `withAnimation` does
    /// double duty: it lets SwiftUI settle the new row's layout as part of
    /// the same transaction this scroll targets, rather than scrolling to an
    /// anchor that hasn't been positioned yet.
    private func scrollToBottomImmediately(reason: String) {
        DiagnosticLog.default.event("scroll: \(reason) resetting isPinnedToBottom", detail: "wasAlready=\(isPinnedToBottom)")
        scrollCoordinator?.forceScrollToBottom()
        isPinnedToBottom = true
        withAnimation {
            scrollProxy?.scrollTo(Self.scrollBottomID, anchor: .bottom)
        }
    }

    // MARK: - Helpers

    private func unavailable(_ title: String, systemImage: String, message: String) -> some View {
        ContentUnavailableView(title, systemImage: systemImage, description: Text(message))
            .frame(maxHeight: .infinity)
    }

    /// A short warning for the approval card. Nil for a safe statement.
    private func dangerNote(_ level: DangerLevel) -> String? {
        switch level {
        case .safe:
            nil
        case let .confirm(reason):
            reasonText(reason)
        case let .typedConfirm(objectName, reason):
            "\(reasonText(reason)) (\(objectName))"
        }
    }

    private func reasonText(_ reason: DangerReason) -> String {
        switch reason {
        case .updateWithoutWhere: L("UPDATE without a WHERE clause")
        case .deleteWithoutWhere: L("DELETE without a WHERE clause")
        case .writeOnProduction: L("Writes to a production database")
        case .dropOnProduction: L("DROP on a production database")
        case .truncateOnProduction: L("TRUNCATE on a production database")
        case .deleteData: L("Deletes data")
        case .dropObject: L("Drops an object")
        case .truncateTable: L("Empties a table")
        case .deleteBatch(let count): L("Contains \(count) data-deleting statements")
        case .dropColumn: L("Drops a column or constraint")
        case .terminateSession: L("Ends another session")
        case .stopServer: L("Stops the server, or lets another one take over")
        case .dropAccount: L("Drops a database account")
        case .emptyDatabase: L("Removes every key of a database")
        case .emptyServer: L("Removes every key of all databases")
        case .swapDatabases: L("Swaps two whole databases")
        case .clearRecords: L("Clears a record of the server")
        case .unrecognizedOnProduction: L("Not recognized as a read on a production database")
        case .externalToolOnProduction(let tool, _): L("Runs \(tool) on a production database")
        case .highPrivilegeGrant(let names): L("Grants \(names.joined(separator: ", ")) on a production server")
        case .write, .unrecognized, .batch, .script, .importRows, .externalTool: AlertWritePrompter.message(for: reason)
        case .batchOnProduction(let count): L("Contains \(count) statements for a production database")
        case .scriptOnProduction(let name): L("Runs \(name) on a production database")
        case .importOnProduction(let table): L("Imports rows into \(table) on a production database")
        case .replaceRows(let table): L("Replaces every row of \(table)")
        }
    }
}

struct TurnView: View {
    let turn: AITurn
    /// This turn is the live one and no token has landed yet → show the
    /// "thinking" indicator instead of an empty bubble (which read as a dark box).
    var isStreaming = false
    /// Opens an artifact as it is now: the one a mention names, or the newest
    /// version of the one a chip links to.
    var onOpenArtifact: (UUID) -> OpenedResult = { _ in .notFound }
    /// Opens the artifact at the version that was written for the answer, for
    /// a chip and for a statement alike.
    var onOpenResult: (UUID, Int) -> OpenedResult = { _, _ in .notFound }
 /// opens the table/view a linkified `@{Name}` mention in the
    /// user's own bubble resolved to — `WorkspaceViewModel.selectObject(id:)`.
    var onOpenObject: (String) -> Void = { _ in }
    /// What the answer can name on the screen its question was about.
    var links: ScreenLinks?
    var onOpenLink: (ScreenLinks.Link, ScreenLinks.Origin) -> Void = { _, _ in }
 /// Cmd-click on a working-block action's payload.
    var onOpenTextInTab: (String) -> Void = { _ in }
 /// opens a mermaid diagram in the answer bubble (or a step's
    /// narration) as its own zoomable tab.
    var onOpenMermaidInTab: (String) -> Void = { _ in }
    /// Called when the turn's height changes without its text changing: the
    /// working block expanding or collapsing, or a mermaid diagram reporting
    /// its rendered height.
    var onLayoutChange: () -> Void = {}
    /// False while a turn streams or is being saved: editing truncates the
    /// transcript, and both still write to the turns it would remove.
    var canEditMessages = true
    /// Every version of this (user) turn's message, oldest first — nav shows
    /// only when this has more than one entry.
    var siblingIDs: [UUID] = []
    /// Opens the composer pre-filled with this message's text, editing it in
    /// place instead of drafting a new send.
    var onEditMessage: (UUID) -> Void = { _ in }
    /// Switches the active version at this turn's fork point.
    var onSelectSibling: (UUID) -> Void = { _ in }

    /// The answer renders as soon as there is any of it — it types out again.
    ///
    /// This used to be withheld until `workDuration` landed, to satisfy
 /// response (only shown when working is complete). The
    /// real reason that gate was needed is that narration and the answer both
    /// arrived as `message.delta`: showing text early meant showing narration
    /// that then jumped into a sub-block. Narration now has its own
    /// `progress.note` channel (berrydb-api's `note_progress`), so `turn.text`
    /// is only ever the answer and there is nothing to hide.
    ///
 /// response is still honoured in the part that matters — the working
    /// block collapses to "Worked for Xs" when the turn settles — but its
    /// literal reading cost streaming, which reads worse than the flicker it
    /// avoided.
    var showsResponseText: Bool {
        !turn.text.isEmpty
    }

    /// Whether this turn has a working block at all.
    var hasWorkingBlock: Bool {
        turn.hadToolCall || turn.hadReasoning || !turn.workSteps.isEmpty || listsReads
    }

    /// An answer that was opened again, or one of the model on this Mac, has
    /// no steps, only the list of what ran for it. Not while it is written:
    /// the list grows then.
    private var listsReads: Bool {
        !isStreaming && turn.work.reads?.calls.isEmpty == false
    }

    /// What is said about the reading once the answer is there.
    var readNotes: [String] {
        guard !isStreaming, showsResponseText, let reads = turn.work.reads else { return [] }
        return AnswerReadsText.notes(reads, hasList: !turn.workSteps.isEmpty || !reads.calls.isEmpty)
    }

    /// Whether the answer can be copied with what ran for it. Not while it is
    /// written, nor where no step is known: the answer alone says the same
    /// then.
    var hasStatementsToCopy: Bool { !isStreaming && showsResponseText && turn.work.reads?.hasSteps == true }

    /// The answer with what ran for it, to copy. Nil without any of that.
    var textWithStatements: String? {
        guard hasStatementsToCopy, let reads = turn.work.reads else { return nil }
        return AnswerReadsText.markdown(turn.text, isComplete: turn.isComplete, reads: reads)
    }

    /// The answer alone, to copy.
    var copiedText: String { AnswerReadsText.message(turn.text, isComplete: turn.isComplete, isStreaming: isStreaming) }

 /// resolves an `@{Name}` mention's exact name against the same
    /// candidate list the composer's autocomplete used, so an already-sent
    /// bubble can re-derive which artifact/object (if any) it points to.
    var mentionCandidates: (String) -> [ArtifactMentionItem] = { _ in [] }

    var body: some View {
        switch turn.role {
        case .user:
            let question = AskedQuestion(turn.text)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 4) {
                    Spacer()
                    if let messageID = turn.messageID, siblingIDs.count > 1,
                       let index = siblingIDs.firstIndex(of: messageID) {
                        siblingNav(currentIndex: index, ids: siblingIDs)
                    }
                    if canEditMessages, question == nil, let messageID = turn.messageID {
                        Button { onEditMessage(messageID) } label: {
                            Image(systemName: "pencil")
                        }
                        .buttonStyle(.borderless)
                        .focusEffectDisabled()
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .iconName(L("Edit Message"))
                    }
                    CopyButton(text: turn.text, help: L("Copy message"))
                    Text(L("You"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)

 // markdown, same as the assistant bubble — pre-process
                // `@{mention}` spans into markdown link syntax first so
                // `MarkdownMessageView`'s AttributedString(markdown:) parse
 // turns them into real links (stays working); the
                // openURL handler below is unchanged, just re-scoped to wrap
                // this instead of a plain Text.
                Group {
                    if let question {
                        AskedQuestionMessage(title: question.title, text: turn.text, onLayoutChange: onLayoutChange)
                    } else {
                        MarkdownMessageView(
                            text: styledMessageMarkdown(turn.text), onOpenMermaidInTab: onOpenMermaidInTab,
                            onLayoutChange: onLayoutChange, keepsMentions: true
                        )
                    }
                }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .foregroundStyle(.white) // Always white text on accent background for high contrast
                    .background(
                        LinearGradient(
                            colors: [BerryTheme.accent, BerryTheme.accent.opacity(0.85)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .environment(\.openURL, OpenURLAction { url in
                        guard url.scheme == RenderedChatBlock.mentionScheme, let host = url.host else { return .discarded }
                        guard let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                            .queryItems?.first(where: { $0.name == "id" })?.value
                        else { return .discarded }
                        switch host {
                        case "artifact":
                            guard let uuid = UUID(uuidString: id) else { return .discarded }
                            _ = onOpenArtifact(uuid)
                        case "object":
                            onOpenObject(id)
                        default:
                            return .discarded
                        }
                        return .handled
                    })
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: "sparkles").accessibilityHidden(true)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(BerryTheme.accent)
                    Text(L("Assistant"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if !turn.text.isEmpty {
                        Spacer()
                        if hasStatementsToCopy {
                            CopyButton(
                                text: textWithStatements ?? copiedText, help: L("Copy message with statements"), symbol: "list.clipboard"
                            )
                        }
                        // Copy the whole reply (raw markdown), next to the per-block copies.
                        CopyButton(text: copiedText, help: L("Copy message"))
                    }
                }
                .padding(.horizontal, 4)

                if !turn.plan.isEmpty {
                    DisclosureGroup {
                        Text(turn.plan)
                            .font(.system(size: 11))
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    } label: {
                        Label(L("Plan"), systemImage: "list.bullet.rectangle")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 10).fill(BerryTheme.bento.opacity(0.5)))
                }

                // `.id(turn.id)` below is load-bearing. `TurnWorkSummary` holds
                // `@State` (`isExpanded`, seeded from `duration`), and SwiftUI
                // reuses state for whatever view occupies the same position in a
                // container. Inside this conditional the blocks of two different
                // turns occupy that position in sequence, so a new turn's block
                // was being handed the previous turn's state — reported as an
                // already-finished turn showing "Worked for Xs" while the new one
                // was still reasoning. Tying identity to the turn forces fresh
                // state per turn.
                // Grouped so the animation modifiers below cover both: a
                // turn whose first round narrates in plain prose instead of
                // calling `note_progress` streams that prose live into
                // `turn.text` (the plain-chat fast path has no way to know
                // yet that a tool call is coming), then has it retroactively
                // moved into the working block's step narration the instant
                // the first tool call arrives (`AISession`'s `.toolCall`
                // case) — `hasWorkingBlock` and `showsResponseText` flip
                // together in that same instant, replacing this whole
                // section's content in one step. Reported live: without an
                // animation tied to that transition, the typing indicator
                // reappearing and the working block appearing read as the
                // dots "jumping" onto the working block's content instead of
                // a contained transition in their own row.
                Group {
                    if hasWorkingBlock {
                        TurnWorkSummary(
                            steps: turn.workSteps,
                            duration: turn.workDuration,
                            workStartedAt: turn.workStartedAt,
                            reads: turn.work.reads,
                            onOpenResult: onOpenResult,
                            onOpenTextInTab: onOpenTextInTab,
                            onOpenMermaidInTab: onOpenMermaidInTab,
                            onLayoutChange: onLayoutChange
                        )
                        .id(turn.id)
                    }

                    if !showsResponseText {
                        // Before the first token, or still working: a live pulse,
                        // never an empty filled bubble.
                        if isStreaming { TypingIndicator() }
                    } else {
                        MarkdownMessageView(
                            text: turn.text, isStreaming: isStreaming, onOpenMermaidInTab: onOpenMermaidInTab,
                            onLayoutChange: onLayoutChange, links: links
                        )
                            .padding(.horizontal, 4)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !isStreaming, AnswerReadsText.hasPlaceholders(turn.text) {
                            Text(verbatim: AnswerReadsText.placeholderNote)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                        }
                        ForEach(readNotes, id: \.self) { note in
                            Text(verbatim: note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 4)
                        }
                        // No pulse beside text that is already arriving.
                        //
                        // This used to render one here so a turn between tool rounds
                        // did not look finished — necessary when the bubble was
                        // withheld until the turn settled, since visible text meant
                        // the turn was over. The answer streams now, so the text
                        // typing out IS the progress signal, and the working block
                        // above still ticks "Working… Ns" for the tool rounds.
                        // Reported as an indicator that never went away: it outlived
                        // the answer whenever `isStreaming` had not yet flipped.
                    }
                }
                .animation(.easeInOut(duration: 0.15), value: hasWorkingBlock)
                .animation(.easeInOut(duration: 0.15), value: showsResponseText)
                // The list and the notes come once the last text is there.
                .onChange(of: isStreaming) { _, _ in
                    if turn.work.reads != nil { onLayoutChange() }
                }

                if turn.isStopped {
                    Label(L("Stopped"), systemImage: "stop.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                } else if !isStreaming, !turn.isComplete {
                    // As in a copy of the answer.
                    Label(L("The answer was stopped before it was complete."), systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }

                if !turn.artifactRefs.isEmpty {
                    ArtifactChips(refs: turn.artifactRefs, open: { self.open($0) }, openNewest: { onOpenArtifact($0) })
                        .padding(.horizontal, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Around the steps of the work too, not only the answer.
            .environment(\.openURL, OpenURLAction { url in
                if let links, let link = links.link(for: url) {
                    onOpenLink(link, links.origin)
                    return .handled
                }
                return AnswerLink.ask(about: url) ? .handled : .discarded
            })
        }
    }

    /// Opens what a chip links to as the answer has it: later answers can have
    /// added versions to the same artifact.
    func open(_ ref: ArtifactRef) -> OpenedResult {
        // Logged at the click site too, so "no artifact entry at all" in the
        // log distinguishes a chip whose action never fires from one whose
        // lookup failed downstream.
        DiagnosticLog.default.event(
            "artifact chip clicked",
            detail: "id=\(ref.artifactID.uuidString) version=\(ref.versionNumber) kind=\(ref.kind) title=\(ref.title)"
        )
        return onOpenResult(ref.artifactID, ref.versionNumber)
    }

    /// Matches `AIPanelView.acceptMention`'s insertion format exactly
    /// (`@{item.name} `) — braces delimit a possibly multi-word name.
    private static let mentionRegex = try! NSRegularExpression(pattern: "@\\{([^{}]+)\\}")

    /// Re-resolves an already-sent `@{Name}` span against the same candidate
    /// list the composer's autocomplete used, by exact (not substring) name
    /// match — a bubble only stored the literal text, not which item was
    /// chosen, so this is the only way to tell "does this still point to
    /// something" when the turn is displayed. Nil (no match — renamed,
    /// deleted, or never resolved) leaves the mention as plain text.
    func resolveMention(_ name: String) -> ArtifactMentionItem? {
        mentionCandidates(name).first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func mentionURL(for item: ArtifactMentionItem) -> URL? {
        var components = URLComponents()
        components.scheme = RenderedChatBlock.mentionScheme
        switch item {
        case .artifact(let artifact):
            components.host = "artifact"
            components.queryItems = [URLQueryItem(name: "id", value: artifact.id.uuidString)]
        case .object(let object):
            components.host = "object"
            components.queryItems = [URLQueryItem(name: "id", value: object.id)]
        }
        return components.url
    }

    /// Renders a user's own message, turning any `@{Name}` span that still
    /// resolves to a live artifact/object into a clickable, brace-stripped
 /// link — an unresolved mention (renamed/deleted since
    /// it was sent) is left exactly as typed, braces and all.
    func styledMessageText(_ text: String) -> AttributedString {
        let nsText = text as NSString
        let matches = Self.mentionRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return AttributedString(text) }

        var result = AttributedString()
        var cursor = 0
        for match in matches {
            let fullRange = match.range
            let nameRange = match.range(at: 1)
            if fullRange.location > cursor {
                result += AttributedString(nsText.substring(with: NSRange(location: cursor, length: fullRange.location - cursor)))
            }
            let name = nameRange.location == NSNotFound ? "" : nsText.substring(with: nameRange)
            if let item = resolveMention(name), let url = mentionURL(for: item) {
                // `Text` renders a `.link` run in the system link/tint color by
                // default, which on this accent-colored bubble background is
                // nearly indistinguishable from the bubble itself — force it
                // back to the same white as the rest of the bubble's text and
                // rely on the underline alone to signal "clickable".
                var linkText = AttributedString("@\(name)")
                linkText.link = url
                linkText.foregroundColor = .white
                linkText.underlineStyle = .single
                result += linkText
            } else {
                result += AttributedString(nsText.substring(with: fullRange))
            }
            cursor = fullRange.location + fullRange.length
        }
        if cursor < nsText.length {
            result += AttributedString(nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor)))
        }
        return result
    }

    /// Same `@{Name}` resolution as `styledMessageText`, but emits markdown
    /// link syntax instead of building an `AttributedString` directly — for
    /// `MarkdownMessageView`, whose `RenderedChatBlock.inline(_:)` turns `[text](url)`
    /// into a real `.link` run via `AttributedString(markdown:)`. Feeding it
    /// raw `@{Name}` (rather than pre-resolving it here) would either leak
    /// the braces as literal text or need its own mention-aware parser — this
 /// keeps mention resolution in exactly one place.
    func styledMessageMarkdown(_ text: String) -> String {
        let nsText = text as NSString
        let matches = Self.mentionRegex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }

        var result = ""
        var cursor = 0
        for match in matches {
            let fullRange = match.range
            let nameRange = match.range(at: 1)
            if fullRange.location > cursor {
                result += nsText.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let name = nameRange.location == NSNotFound ? "" : nsText.substring(with: nameRange)
            if let item = resolveMention(name), let url = mentionURL(for: item) {
                result += "[@\(name)](\(url.absoluteString))"
            } else {
                result += nsText.substring(with: fullRange)
            }
            cursor = fullRange.location + fullRange.length
        }
        if cursor < nsText.length {
            result += nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
        }
        return result
    }

    /// `‹ i/N ›` version nav for a user turn with more than one edited
 /// variant at its fork point.
    @ViewBuilder
    private func siblingNav(currentIndex: Int, ids: [UUID]) -> some View {
        HStack(spacing: 2) {
            Button { onSelectSibling(ids[max(0, currentIndex - 1)]) } label: {
                Image(systemName: "chevron.left")
            }
            .iconName(L("Previous version"))
            .disabled(currentIndex == 0)

            Text(verbatim: "\(currentIndex + 1)/\(ids.count)")
                .monospacedDigit()

            Button { onSelectSibling(ids[min(ids.count - 1, currentIndex + 1)]) } label: {
                Image(systemName: "chevron.right")
            }
            .iconName(L("Next version"))
            .disabled(currentIndex == ids.count - 1)
        }
        .buttonStyle(.borderless)
        .focusEffectDisabled()
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.secondary)
    }
}

/// A streamed token rewrites only the last turn, but the panel's `body`
/// re-runs and builds a new `TurnView` for every visible turn, each with new
/// closures. Swift cannot compare closures, so without `==` there is no way
/// to tell an unchanged turn from a changed one; `.equatable()` in the
/// transcript makes SwiftUI use this comparison. The action closures only
/// forward to the panel controller, so leaving them out of `==` loses
/// nothing. `mentionCandidates` is called during `body`, and Observation
/// records the `@Observable` properties a `body` reads as that view's
/// dependencies, so a change to the workspace state it reads updates this
/// view without going through `==`. Saved artifacts come from a store read
/// instead, so an `@{Name}` that names an artifact saved after the message
/// was rendered links on the turn's next change. A mention is picked from
/// those same candidates in the composer, so it normally resolves already.
extension TurnView: Equatable {
    nonisolated static func == (lhs: TurnView, rhs: TurnView) -> Bool {
        lhs.turn == rhs.turn
            && lhs.isStreaming == rhs.isStreaming
            && lhs.canEditMessages == rhs.canEditMessages
            && lhs.siblingIDs == rhs.siblingIDs
            && lhs.links === rhs.links
    }
}

/// One turn's whole "working" activity — one sub-block per
/// completed round, under a single collapse. Live-ticking "Working… Ns"
/// header while active, "Worked for Xs" once `duration` lands.
///
/// The body is `steps` only. A reasoning-mode model's raw chain-of-thought
/// used to be rendered here too, on the theory that it was free progress
/// text — but asks for a bounded description of each action, which the
/// trace is not, and rendering it was the dominant cost in the panel:
/// re-joining every prior step per render, then re-parsing the whole
/// accumulated string through `ChatMarkdown.parse` per token. Quadratic, and
/// with 191 reasoning events in one turn it saturated
/// the MainActor until the client ran ~14s behind a finished backend. The
/// description now comes from `AIWorkStep.narration`, which the model is
/// asked for explicitly and which every provider produces.
///
/// Expand/collapse is a PURE function of current state (`autoExpanded`),
/// not event-driven `@State` transitions — the round-boundary reset
/// (`AITurn.text` is replaced wholesale with a new round's first chunk,
/// never observably passing through "empty") means there is no reliable
/// edge to hook an `onChange` on for "this round's content just started."
///
/// The condition is simply "has the work settled": expanded until
/// `duration` lands from `message.complete`, collapsed after. It used to
/// also collapse as soon as narration text existed, on the assumption that
/// visible text was what replaced the working block on screen — but
/// `TurnView.showsResponseText` now withholds the bubble until that same
/// `duration` arrives (response), so text can exist
/// while still hidden and collapsing on it would leave the turn blank. Using
/// one signal for both also retires the narration/answer flicker the old
/// two-signal form could not avoid.
struct TurnWorkSummary: View {
    let steps: [AIWorkStep]
    let duration: TimeInterval?
    let workStartedAt: Date?
    let reads: AnswerReads?
    var onOpenResult: (UUID, Int) -> OpenedResult = { _, _ in .notFound }
    var onOpenTextInTab: (String) -> Void = { _ in }
    var onOpenMermaidInTab: (String) -> Void = { _ in }
    /// Called when this block expands or collapses, so the transcript can
    /// re-anchor its scroll — the height changed but no text did.
    var onLayoutChange: () -> Void = {}

    @State private var isExpanded: Bool

    init(
        steps: [AIWorkStep], duration: TimeInterval?, workStartedAt: Date?, reads: AnswerReads? = nil,
        onOpenResult: @escaping (UUID, Int) -> OpenedResult = { _, _ in .notFound },
        onOpenTextInTab: @escaping (String) -> Void = { _ in },
        onOpenMermaidInTab: @escaping (String) -> Void = { _ in },
        onLayoutChange: @escaping () -> Void = {}, isExpanded: Bool? = nil
    ) {
        self.steps = steps
        self.duration = duration
        self.workStartedAt = workStartedAt
        self.reads = reads
        self.onOpenResult = onOpenResult
        self.onOpenTextInTab = onOpenTextInTab
        self.onOpenMermaidInTab = onOpenMermaidInTab
        self.onLayoutChange = onLayoutChange
        _isExpanded = State(initialValue: isExpanded ?? (duration == nil && Self.listed(steps, reads).isEmpty))
    }

    var autoExpanded: Bool {
        !isSettled
    }

    /// The calls to list where no steps are left, as for an answer that was
    /// opened again.
    var listedCalls: [AnswerReads.Call] { Self.listed(steps, reads) }

    /// What the list leaves out. Said once nothing is added to it any more.
    var listNotes: [String] {
        guard isSettled, let reads else { return [] }
        return AnswerReadsText.listNotes(reads, hasEveryCall: !steps.isEmpty)
    }

    private static func listed(_ steps: [AIWorkStep], _ reads: AnswerReads?) -> [AnswerReads.Call] {
        steps.isEmpty ? reads?.calls ?? [] : []
    }

    /// Whether this block's own turn has finished working. Drives the header's
    /// "Working… Ns" vs "Worked for Xs", and is exposed so that choice is
    /// testable per turn — a new turn showing the previous turn's settled label
    /// was reported, and the header alone gives nothing to assert on.
    var isSettled: Bool {
        duration != nil || !listedCalls.isEmpty
    }

    var hasBody: Bool {
        !steps.isEmpty || !listedCalls.isEmpty
    }

    var body: some View {
        Group {
            // No round has completed yet, so there is no sub-block to show —
            // a plain line, not a disclosure that opens onto nothing.
            if hasBody {
                DisclosureGroup(isExpanded: $isExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        // `id: \.id`, not `\.offset`: `AIWorkStep` has a
                        // stable identity precisely so removing one (e.g. a
                        // preview-only step dropped once its text promotes
                        // into the answer, see `AIWorkBlock.promoteProvisionalText`)
                        // does not reshuffle every later step's positional
                        // identity — prevents swift_task_dealloc crash
                        // triggered by array mutation.
                        ForEach(steps, id: \.id) { step in
                            WorkStepRow(
                                step: step,
                                // A property of the TURN, never of a step or
                                // its position (keying this on
                                // index/count let opening a new step flip an
                                // EARLIER step's flag true→false→true,
                                // crashing `MarkdownMessageView`'s per-row
                                // throttle Task from being recreated too
                                // fast). Every row in a turn reads the same
                                // value, which can therefore only ever
                                // settle once, never flip back.
                                isStreaming: !isSettled,
                                onOpenResult: onOpenResult,
                                onOpenTextInTab: onOpenTextInTab,
                                onOpenMermaidInTab: onOpenMermaidInTab
                            )
                        }
                        // The list does not change any more, so its order is
                        // identity enough.
                        ForEach(Array(listedCalls.enumerated()), id: \.offset) { index, call in
                            // Open, since nothing else tells one call from
                            // the next here.
                            ActionRow(
                                action: AIToolAction(call), onOpenInTab: onOpenTextInTab, onOpenResult: onOpenResult,
                                previousTime: index > 0 ? listedCalls[index - 1].startedAt : nil, isExpanded: true
                            )
                        }
                        ForEach(listNotes, id: \.self) { note in
                            Text(verbatim: note)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 3)
                } label: { header }
            } else {
                header
            }
        }
        // Smooth height transition when a second tool-call round appends a new step:
        // avoids an instant height snap that causes elements below this block
        // (such as the typing indicator in TurnView) to appear to jump.
        // Keyed on `steps.count`, not `steps` itself: a step's
        // `provisionalText` grows on every streamed token, and animating
        // that per character would reintroduce per-token layout overhead.
        // Count only changes once per round.
        .animation(.easeInOut(duration: 0.15), value: steps.count)
        .padding(.leading, 8)
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color.secondary.opacity(0.25))
                .frame(width: 2)
        }
        .onChange(of: autoExpanded) { _, newValue in isExpanded = newValue }
        // Report the height change upward: the panel cannot observe this
        // `@State`, and a toggle moves no text, so without this its scroll
        // position went stale and left new content off screen.
        .onChange(of: isExpanded) { _, _ in onLayoutChange() }
    }

    /// How long the work took and what was read in it. Nil while it goes on.
    var settledText: String? {
        guard isSettled else { return nil }
        return [duration.map { settledLabel($0) }, reads.flatMap { AnswerReadsText.summary($0) }].compactMap(\.self).joined(separator: " · ")
    }

    @ViewBuilder
    private var header: some View {
        if let settledText {
            Text(verbatim: settledText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if let workStartedAt {
            // Pure string formatting off `context.date` each tick — no
            // Task/MainActor work, so this can't feed the app's known
            // MainActor-congestion failure class.
            TimelineView(.periodic(from: workStartedAt, by: 1)) { context in
                Text(workingLabel(elapsed: context.date.timeIntervalSince(workStartedAt)))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(L("Working…"))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private func workingLabel(elapsed: TimeInterval) -> String {
        "\(L("Working…")) \(Self.elapsedLabel(elapsed))"
    }

    private func settledLabel(_ duration: TimeInterval) -> String {
        "\(L("Worked")) \(Self.elapsedLabel(duration))"
    }

 /// `mm:ss` below an hour, `h:mm:ss` past it ('s mock:
    /// `00:18`, `1:01:01`) — digits need no localization, unlike the old
    /// "Working… 5s"/"5m 3s" word-based phrasing this replaces. The same
    /// formatter backs both the live "Working" header and the settled
    /// "Worked" one, so the number reads continuously across the collapse
    /// rather than switching phrasing at the exact moment it stops moving.
    static func elapsedLabel(_ interval: TimeInterval) -> String {
        let totalSeconds = max(0, Int(interval.rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

/// One step's sub-block: un-narrated preview prose (if
/// this step is still buffering `message.delta` text, see
/// `AIWorkBlock.appendProvisionalText`) above its natural-language
/// description, followed by the action badge(s) for the tool(s) that ran —
/// description first, action after, so the reader learns what is about to
/// happen before seeing it happen. A step with a
/// tool call but no narration (e.g. a lone `run_sql` with nothing to say
/// about it — the accepted gap when the model skips `note_progress`; see
/// the plan's decision not to synthesize one) still shows its action row
/// alone.
struct WorkStepRow: View {
    let step: AIWorkStep
    /// A property of the TURN (see `TurnWorkSummary`'s call site), never of
    /// this step or its position — threaded through so `MarkdownMessageView`'s
    /// reparse throttle engages for a still-open step's narration the same
    /// way it does for the main answer bubble.
    var isStreaming = false
    var onOpenResult: (UUID, Int) -> OpenedResult = { _, _ in .notFound }
    var onOpenTextInTab: (String) -> Void = { _ in }
    var onOpenMermaidInTab: (String) -> Void = { _ in }

    /// The button's action, named so a test can exercise the wiring without
    /// driving SwiftUI. `body` calls exactly this.
    func open(_ ref: ArtifactRef) -> OpenedResult {
        onOpenResult(ref.artifactID, ref.versionNumber)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            // Un-narrated `message.delta` prose this step is still
            // buffering (keeps description inside the active working block) — rendered above the real
            // narration since prose always precedes a round's own note
            // within the stream, not after it.
            if !step.provisionalText.isEmpty {
                MarkdownMessageView(text: step.provisionalText, isStreaming: isStreaming, onOpenMermaidInTab: onOpenMermaidInTab)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !step.narration.isEmpty {
                MarkdownMessageView(text: step.narration, isStreaming: isStreaming, onOpenMermaidInTab: onOpenMermaidInTab)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            // One row per action, expandable into its inputs/outputs
 // ('s `Search … Completed` block with its
            // bullets). Every tool call publishes an action the instant it
            // starts (`AIWorkBlock.toolCallStarted`), so a step with no
            // narration and no actions can't happen from a real tool call —
            // only from a bare `progress.note` with nothing following it,
            // which correctly renders narration alone, nothing here.
            ForEach(Array(step.actions.enumerated()), id: \.offset) { _, action in
                ForEach(Array(action.statements.enumerated()), id: \.offset) { _, statement in
                    ActionRow(action: statement, onOpenInTab: onOpenTextInTab, onOpenResult: onOpenResult)
                }
            }
            // What this step actually produced, openable. Previously the row
            // ended at the action badge above — inert `Label` text — so a user
            // clicking the action that created a tab got no response at all
 // A step with no artifact renders nothing here
            // rather than a dead affordance.
            ForEach(Array(step.artifactRefs.enumerated()), id: \.offset) { _, ref in
                ResultOpener { show in
                    Button { show(self.open(ref)) } label: {
                        Label(ref.title, systemImage: ref.kind.systemImage)
                            .font(.system(size: 9, weight: .semibold))
                            .lineLimit(1)
                    }
                    .buttonStyle(.link)
                    .help(ref.kind.openHelp(ref.title))
                    .disabled(!ref.kind.isKnown)
                }
            }
        }
    }
}

/// One chip per artifact that the tools of a turn touched. A sibling of the
/// answer, not a `ChatBlock` case: unlike mermaid/table, which are parsed out
/// of the model's own markdown text, an artifact ref is structured data already
/// known at tool-call time (`AISession`'s `recordArtifactRef`).
struct ArtifactChips: View {
    let refs: [ArtifactRef]
    let open: (ArtifactRef) -> OpenedResult
    let openNewest: (UUID) -> OpenedResult
    /// The reasons it starts with can be given, by the place of the chip.
    var problems: [Int: String] = [:]

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(Array(refs.enumerated()), id: \.offset) { index, ref in
                ResultOpener(problem: problems[index]) { show in
                    Button { show(self.open(ref)) } label: {
                        Label(ref.title, systemImage: ref.kind.systemImage)
                            .font(.caption2)
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderless)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(BerryTheme.bento.opacity(0.5)))
                    .help(ref.kind.openHelp(ref.title))
                    .disabled(!ref.kind.isKnown)
                    .contextMenu {
                        if ref.kind.isKnown {
                            Button(L("Open the newest version")) { show(openNewest(ref.artifactID)) }
                        }
                    }
                }
            }
        }
    }
}

/// A button that opens what was written for an answer, with the reason below
/// it where that did not open.
struct ResultOpener<Content: View>: View {
    /// The value it starts with can be given.
    @State var problem: String? = nil
    /// The button. It hands on what came of its action.
    @ViewBuilder let content: (@escaping (OpenedResult) -> Void) -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            content { opened in
                let reason = AnswerReadsText.problem(opened)
                problem = reason
                if let reason { AccessibilityNotification.Announcement(reason).post() }
            }
            if let problem { ProblemLabel(problem) }
        }
    }
}

/// One action inside a sub-block: friendly label + status on the right, and — if
/// the tool reported any — an expandable list of the inputs it ran with and what
/// came back ('s `Search … Completed` with its bullets).
///
/// An action with no detail is rendered as a plain row, NOT a disclosure,
/// avoiding an empty interactive disclosure when there is nothing to expand.
struct ActionRow: View {
    let action: AIToolAction
    /// Cmd-click target: hands the action's full argument to the workspace to
    /// open as a tab.
    var onOpenInTab: (String) -> Void = { _ in }
    var onOpenResult: (UUID, Int) -> OpenedResult = { _, _ in .notFound }
    /// When the call in the row above began, in a list where the day is shown
    /// only where it changes.
    var previousTime: Date? = nil
    /// The value it starts with can be given.
    @State var isExpanded = false
    @State private var isInspecting = false

    private var call: AnswerReads.Call? { action.calls.first }

    /// Where the rows that the assistant was given, or a part of, are kept.
    var keptResult: (id: UUID, version: Int)? {
        guard let call, call.outcome == .done, call.gaveRows, let id = call.artifactID, let version = call.artifactVersion
        else { return nil }
        return (id, version)
    }

    /// What a click should do, as a value. `@State` has no storage outside a
    /// rendered view tree, so a method that flipped `isInspecting` could not be
    /// asserted on from a test — this returns the decision instead, and `body`
    /// applies it. The branch is worth testing because both gestures share one
    /// hit target: getting it wrong silently collapses them into whichever
    /// branch was written last.
    enum Gesture: Equatable { case none, inspect, openInTab(String) }

    /// A statement of which only the start is kept can be read, and is not
    /// opened in a tab.
    func gesture(commandHeld: Bool) -> Gesture {
        guard action.isInspectable, let payload = action.payload else { return .none }
        return commandHeld && !action.isPayloadCut ? .openInTab(payload) : .inspect
    }

    var body: some View {
        if action.hasDetail || action.isInspectable || keptResult != nil {
            DisclosureGroup(isExpanded: $isExpanded) {
                VStack(alignment: .leading, spacing: 2) {
                    if action.isInspectable { payloadPreview }
                    detailList(action.inputs)
                    if !action.outputs.isEmpty {
                        Text(L("Result"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        detailList(action.outputs)
                    }
                    if let keptResult {
                        ResultOpener { show in
                            Button(L("Open the result")) { show(onOpenResult(keptResult.id, keptResult.version)) }
                                .buttonStyle(.link)
                                .font(.system(size: 9, weight: .semibold))
                        }
                    }
                }
                .padding(.top, 2)
            } label: { header }
        } else {
            // The insets that a DisclosureGroup of macOS 27 gives its label,
            // so that the rows are in line.
            header
                .padding(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 4))
        }
    }

    /// One truncated line of what ran/was written/was read. Click inspects the
    /// whole thing in a popover; Cmd-click opens it as a tab instead — the same
    /// pair of gestures a link uses elsewhere in the app, so it needs no
    /// explanatory chrome beyond the tooltip.
    @ViewBuilder
    private var payloadPreview: some View {
        let payload = action.payload ?? ""
        Button {
            switch gesture(commandHeld: NSEvent.modifierFlags.contains(.command)) {
            case .none: break
            case .inspect: isInspecting = true
            case let .openInTab(text): onOpenInTab(text)
            }
        } label: {
            Text(Self.oneLine(payload))
                .font(.system(size: 9, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .foregroundStyle(BerryTheme.accent)
        .help(action.isPayloadCut ? L("Click to view") : L("Click to view, Cmd-click to open in a tab"))
        .popover(isPresented: $isInspecting, arrowEdge: .bottom) {
            payloadPopover(payload)
        }
    }

    private func payloadPopover(_ payload: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(AIToolDisplay.label(for: action.name))
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if !action.isPayloadCut { CopyButton(text: payload, help: L("Copy")) }
            }
            ScrollView {
                Text(payload)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if action.isPayloadCut {
                Text(L("Only the start of this text is kept."))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else {
                Button(L("Open in a tab")) {
                    isInspecting = false
                    onOpenInTab(payload)
                }
                .buttonStyle(.link)
                .font(.system(size: 10))
            }
        }
        .padding(12)
        .frame(width: 420, height: 260)
    }

    /// The time in the row. VoiceOver keeps the day, as it reads each row alone.
    func shownTime(of call: AnswerReads.Call, now: Date = Date()) -> String {
        ReadTime.text(call.startedAt, now: previousTime ?? now)
    }

    /// The statement can have run later than the time in the row, once it was
    /// approved. Nil for a row without a time or a statement.
    var timeHelp: String? { call.flatMap { AnswerReadsText.timeNote(for: $0) } }

    @ViewBuilder
    private var header: some View {
        if let call {
            headerLine(Text(verbatim: "\(shownTime(of: call))  \(AnswerReadsText.result(call))").help(timeHelp ?? ""))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(AnswerReadsText.spoken(call, time: ReadTime.text(call.startedAt)))
                .accessibilityHint(timeHelp ?? "")
        } else {
            headerLine(Text(verbatim: statusText))
        }
    }

    private func headerLine(_ result: some View) -> some View {
        HStack(spacing: 6) {
            Label(
                AIToolDisplay.label(for: action.name),
                systemImage: AIToolDisplay.systemImage(for: action.name)
            )
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(BerryTheme.accent)
            Spacer()
            result
                .font(.system(size: 9))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(didFail ? Color.red : Color.secondary)
        }
    }

    /// By the call where there is one: a tool that ran several statements is
    /// completed also when one of them failed. A step that was stopped or
    /// denied is no failure: a person or a setting decided so. Each of them has
    /// its word in the row, so the colour is not the only sign.
    var didFail: Bool {
        guard let call else { return action.status == .failed }
        return call.outcome == .failed
    }

    /// Localized here rather than in `AIToolAction.statusLabel`, which is in
    /// BerryAI and must stay display-language-neutral.
    private var statusText: String {
        switch action.status {
        case .running: return L("Running")
        case .completed: return L("Completed")
        case .denied: return L("Denied")
        case .failed: return L("Failed")
        case .stopped: return L("Stopped")
        }
    }

    /// Collapses whitespace so a multi-line statement still previews as one
    /// readable line rather than showing only its first (often `SELECT`) word.
    private static func oneLine(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func detailList(_ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text(verbatim: "• \(item)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Raw tool name → a short, friendly action label + icon for the working
/// block's sub-blocks — display-only, never touches
/// dispatch/policy (the registry stays server-authoritative,
/// Names mirror `berrydb-api/src/ai/
/// tool_registry.rs`'s `builtin_descriptors`; an unmapped/newer tool name
/// (a client that hasn't shipped a matching entry yet) falls back to the
/// raw name and a generic gear icon rather than hiding the sub-block.
enum AIToolDisplay {
    private static let byName: [String: (label: String, systemImage: String)] = [
        "get_schema": (L("Reading schema"), "list.bullet.rectangle"),
        "propose_sql": (L("Drafting SQL"), "pencil"),
        "propose_query": (L("Drafting query"), "pencil"),
        "run_sql": (L("Running SQL"), "bolt"),
        "get_sample_rows": (L("Sampling rows"), "tablecells"),
        "read_current_tab": (L("Reading tab"), "doc.text"),
        "get_open_tabs": (L("Reading tabs"), "doc.on.doc"),
        "run_tab_statements": (L("Running statements"), "bolt"),
        "explain_query": (L("Explaining query"), "text.magnifyingglass"),
        "create_debug_tab": (L("Creating tab"), "plus.rectangle"),
        "get_stats": (L("Analyzing stats"), "chart.bar"),
        "graph_query": (L("Querying graph"), "point.3.connected.trianglepath.dotted"),
        "preview_migration": (L("Reviewing migration"), "arrow.triangle.branch"),
        "simulate_impact": (L("Analyzing impact"), "bolt.badge.a"),
        "get_daily_review": (L("Reading review"), "doc.text.magnifyingglass"),
        "get_ui_state": (L("Reading UI state"), "macwindow"),
        "query_ui_graph": (L("Querying UI"), "point.3.connected.trianglepath.dotted"),
        "search_conversation": (L("Searching history"), "magnifyingglass"),
        "search_schema": (L("Searching schema"), "magnifyingglass"),
        "get_slow_queries": (L("Analyzing queries"), "tortoise"),
        "perform_ui_action": (L("Navigating UI"), "cursorarrow.click"),
        "list_skills": (L("Listing skills"), "list.bullet"),
        "load_skill": (L("Loading skill"), "puzzlepiece"),
        "get_artifact": (L("Reading artifact"), "doc"),
        "get_artifact_overview": (L("Reading artifact"), "doc"),
        "read_artifact_chunk": (L("Reading artifact"), "doc"),
    ]

    static func label(for toolName: String) -> String { byName[toolName]?.label ?? toolName }
    static func systemImage(for toolName: String) -> String { byName[toolName]?.systemImage ?? "gearshape" }
}

/// Shared pulsing dot row: `TypingIndicator` uses it before the first token,
/// `TurnView` also renders it bare (no bubble/label) below text from an
/// earlier round while the turn is still going — otherwise a turn that
/// already has text renders nothing during a tool-call round trip, which
/// reads as "done" when more is actually coming.
/// One dot of the streaming pulse.
///
/// `Circle` has no intrinsic size — it fills whatever space is proposed. The
/// original wrote `.frame(...)` first and `.foregroundStyle`/`.opacity` after,
/// and those re-propose the parent's size to the shape underneath, so each dot
/// grew to fill the panel width and spilled out of its container. Sizing has to
/// be the OUTERMOST modifier here.
///
/// `phase` is a plain 0...1 value from wall-clock time (`PulsingDots`
/// below), not an `Animation.repeatForever()` — see that type's doc comment.
struct PulsingDot: View {
    let phase: Double
    let diameter: CGFloat = 6

    private var opacity: Double {
        0.25 + 0.75 * (0.5 + 0.5 * sin(phase * 2 * .pi))
    }

    var body: some View {
        Circle()
            .fill(Color.secondary)
            .opacity(opacity)
            .frame(width: diameter, height: diameter)
            .fixedSize()
    }
}

/// `Animation.repeatForever()` can misbehave when its host view is
/// inserted/removed while an ancestor's own `.animation(value:)` transaction
/// is active — which happens whenever this row appears or disappears, since
/// `TurnView` wraps that transition in one. Driving the pulse from
/// `TimelineView(.animation)` instead (same technique `TurnWorkSummary`'s
/// elapsed-time label uses) sidesteps it: no `Animation` object here for an
/// ambient transaction to catch.
private struct PulsingDots: View {
    var body: some View {
        TimelineView(.animation) { context in
            let phase = context.date.timeIntervalSinceReferenceDate / 0.6
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    PulsingDot(phase: phase - Double(index) * (0.2 / 0.6))
                }
            }
        }
        .fixedSize()
    }
}

/// Deterministic local feedback shown before any network preflight returns.
/// The text follows the app locale; it does not influence the model's language.
struct TypingIndicator: View {
    var body: some View {
        HStack(spacing: 10) {
            PulsingDots()
            Text(L("Preparing response…"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
        .accessibilityLabel(L("Preparing response…"))
    }
}

/// Listens to NSScrollView bounds notifications to accurately track whether the user is
/// pinned near the bottom (distanceToBottom <= 40px), avoiding false-positive off-screen triggers
/// when streamed content expands the document view.
struct ScrollViewTracker: NSViewRepresentable {
    @Binding var isPinnedToBottom: Bool
    /// Hands the coordinator back to the parent view once, so an explicit
    /// user action outside this view's own closure (`AIPanelView.send()`)
    /// can call `Coordinator.forceScrollToBottom()` directly — see its doc
    /// comment.
    var onCoordinatorReady: (Coordinator) -> Void = { _ in }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        onCoordinatorReady(context.coordinator)
        DispatchQueue.main.async {
            if let scrollView = view.enclosingScrollView {
                context.coordinator.setup(scrollView: scrollView, tracker: self)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let scrollView = nsView.enclosingScrollView {
                context.coordinator.setup(scrollView: scrollView, tracker: self)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    /// `@MainActor` because every member touches MainActor-only AppKit state —
    /// `NSScrollView.contentView`/`documentView`, `NSApp.currentEvent`, and the
    /// `isPinnedToBottom` binding. Without it the compiler emitted 24 warnings
    /// here (all of `warn.md`), each correctly pointing out a cross-actor read;
    /// the annotation is what the diagnostics' own notes asked for, not a
    /// suppression. The `@objc` notification selectors and `Timer` callback are
    /// already delivered on the main run loop, so nothing changes at runtime.
    @MainActor
    final class Coordinator: NSObject {
        private weak var scrollView: NSScrollView?
        private var tracker: ScrollViewTracker?
        private(set) var isUserScrolling = false
        private var userScrollTimer: Timer?
        /// Test seam — `NSApp.currentEvent` cannot be posed as any particular
        /// value from a test (it reflects whatever the real event queue last
        /// dispatched, which is `nil`/unpredictable under `swift test`'s
        /// headless run loop), so this defaults to the real API in
        /// production and lets a test substitute a fixed value instead.
        var currentEventType: () -> NSEvent.EventType? = { NSApp.currentEvent?.type }
        /// Runs when a live scroll gesture ends within the pinned distance of
        /// the bottom. The panel skips automatic scrolls while a gesture is in
        /// progress, so content that streamed in meanwhile is still below the
        /// view. Decided from the measured distance rather than
        /// `isPinnedToBottom`, whose update from `checkBottomState` is only
        /// queued at this point.
        var onLiveScrollEndedNearBottom: () -> Void = {}

        func setup(scrollView: NSScrollView, tracker: ScrollViewTracker) {
            self.tracker = tracker
            guard self.scrollView !== scrollView else { return }
            self.scrollView = scrollView

            let nc = NotificationCenter.default
            nc.removeObserver(self)

            nc.addObserver(
                self,
                selector: #selector(onWillStartLiveScroll(_:)),
                name: NSScrollView.willStartLiveScrollNotification,
                object: scrollView
            )
            nc.addObserver(
                self,
                selector: #selector(onDidEndLiveScroll(_:)),
                name: NSScrollView.didEndLiveScrollNotification,
                object: scrollView
            )
            nc.addObserver(
                self,
                selector: #selector(onScrollBoundsChanged(_:)),
                name: NSView.boundsDidChangeNotification,
                object: scrollView.contentView
            )
        }

        /// Called from an explicit user action (submitting a prompt) that
        /// unambiguously means "take me to the bottom, watch what happens
        /// next" — cancels whatever scroll-tracking state was in progress,
        /// including residual/momentum scrolling from a gesture that ended
        /// just before the action. Reported live: `send()` resetting
        /// `isPinnedToBottom = true` and scrolling immediately wasn't
        /// enough on its own — a real `willStartLiveScrollNotification`
        /// fired shortly before submitting (the tail of an earlier scroll
        /// gesture) left `isUserScrolling` genuinely true for a bit longer,
        /// so `checkBottomState` correctly-per-its-own-logic unpinned the
        /// view again moments after the explicit scroll, undoing it.
        func forceScrollToBottom() {
            isUserScrolling = false
            userScrollTimer?.invalidate()
            userScrollTimer = nil
            tracker?.isPinnedToBottom = true
        }

        @objc private func onWillStartLiveScroll(_ notification: Notification) {
            isUserScrolling = true
        }

        @objc private func onDidEndLiveScroll(_ notification: Notification) {
            isUserScrolling = false
            checkBottomState()
            if let distance = distanceToBottom(), distance <= Self.pinnedDistance {
                onLiveScrollEndedNearBottom()
            }
        }

        @objc private func onScrollBoundsChanged(_ notification: Notification) {
            // `isUserScrolling` must already be true — set reliably by
            // `onWillStartLiveScroll` — before this extends/refreshes it.
            // `NSApp.currentEvent` is a global "last dispatched event"
            // reference, not scoped to this specific bounds-change
            // notification or to whether a scroll session is actually
            // happening on THIS scroll view; using it alone to ORIGINATE
            // `isUserScrolling = true` let a burst of content-growth-driven
            // bounds changes (e.g. the two new turns a `send()` appends,
            // laid out over several frames) get misread as user scrolling
            // whenever the stale global event happened to look scroll-shaped
            // — reported live as the transcript no longer auto-scrolling
            // right after submitting a prompt. This only ever keeps an
            // ALREADY-real scroll session's timer alive through continued
            // bounds changes; it never starts one.
            if isUserScrolling, let eventType = currentEventType(),
               eventType == .scrollWheel || eventType == .leftMouseDragged {
                userScrollTimer?.invalidate()
                // `Timer`'s closure is `@Sendable`, so it cannot touch this
                // MainActor-isolated instance directly even though the timer
                // fires on the main run loop. Hop explicitly.
                userScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.isUserScrolling = false
                    }
                }
            }
            checkBottomState()
        }

        private static let pinnedDistance: CGFloat = 45

        private func distanceToBottom() -> CGFloat? {
            guard let scrollView, let documentView = scrollView.documentView else { return nil }
            let visibleHeight = scrollView.contentView.bounds.height
            let contentHeight = documentView.bounds.height
            let currentY = scrollView.contentView.bounds.origin.y
            return contentHeight - (currentY + visibleHeight)
        }

        private func checkBottomState() {
            guard let tracker, let distanceToBottom = distanceToBottom() else { return }

            if distanceToBottom <= Self.pinnedDistance {
                if !tracker.isPinnedToBottom {
                    // Diagnostic-only, chasing a live report that submitting
                    // a prompt doesn't scroll to the new turns — logged only
                    // on the actual false->true transition, not every call
                    // (this fires on every scroll-view bounds change,
                    // including ones content growth causes while streaming).
                    DiagnosticLog.default.event(
                        "scroll: isPinnedToBottom -> true (checkBottomState)",
                        detail: "distanceToBottom=\(Int(distanceToBottom))"
                    )
                    DispatchQueue.main.async {
                        tracker.isPinnedToBottom = true
                    }
                }
            } else if isUserScrolling {
                if tracker.isPinnedToBottom {
                    DiagnosticLog.default.event(
                        "scroll: isPinnedToBottom -> false (checkBottomState, user scrolled)",
                        detail: "distanceToBottom=\(Int(distanceToBottom))"
                    )
                    DispatchQueue.main.async {
                        tracker.isPinnedToBottom = false
                    }
                }
            }
        }

        // `deinit` stays nonisolated, so it cannot read the MainActor-isolated
        // `userScrollTimer`. It does not need to: the timer is non-repeating
        // and captures `self` weakly, so the run loop's reference outlives this
        // object at worst until one 0.3s fire that finds `self == nil` and does
        // nothing before the timer invalidates itself. No retain cycle, no
        // callback into freed memory.
        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }
}

/// Lets Return approve what a card asks for, only while the card itself has
/// the keyboard. A default button would take the key from the whole window,
/// so that Return on Deny could approve a write.
struct ReturnInCard: ViewModifier {
    /// What VoiceOver says when the card gets the keyboard.
    let title: String
    /// What VoiceOver adds, such as why Return waits.
    var hint: String?
    var isEnabled = true
    let action: () -> Void
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            // The workspace shows no focus rings, and here the focus decides
            // what Return does.
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: BerryTheme.Radius.bento).strokeBorder(BerryTheme.accent, lineWidth: 2)
                }
            }
            // Behind the content and not around it: around it, the key would
            // come here first from every button and field of the card.
            .background {
                Color.clear
                    .contentShape(Rectangle())
                    .focusable(interactions: .edit)
                    .focused($isFocused)
                    .onKeyPress(.return, phases: .down) { _ in
                        guard isEnabled else { return .ignored }
                        action()
                        return .handled
                    }
                    .accessibilityElement()
                    .accessibilityLabel(title)
                    .accessibilityHint(hint ?? "")
            }
    }
}

/// A button of an approval card. Return does what the button with the
/// keyboard says, where macOS itself only takes Space.
private struct CardButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .onKeyPress(.return, phases: .down) { _ in
                action()
                return .handled
            }
    }
}
