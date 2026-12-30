import AppKit
import BerryAI
import BerryLicense
import SwiftUI

/// License management sheet: shows the current entitlement, activates a
/// key, starts a trial, and lists server-driven plans. Wired to
/// `LicenseManager`; all verification is offline.
struct LicenseView: View {
    @Bindable var license: LicenseManager
    @ObservedObject var purchases: AppStorePurchases

    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @State private var restoreEmail = ""
    @State private var signInEmail: String
    @State private var signInCode = ""
    @State private var working: WorkingAction?
    @State private var isAddingCredit = false
    @State private var balance: AIPanelController.Balance?
    @State private var deletionMode: AccountDeletionFlow.Mode?
    /// The address the error line's cancel button hands to the flow.
    @State private var deletionEmail: String?

    /// Seeded from the AI panel's own already-cached balance (when there is
    /// one) so the sheet doesn't start blank every time it's reopened —
    /// `balance` above is fresh `@State` on each presentation, and this
    /// sheet's own poll can take a moment (cold TLS handshake, or the
    /// provider being slow) to land its first value. This is a one-time
    /// snapshot at open, not a live binding; the `.task` poll below takes
    /// over immediately after.
    init(
        license: LicenseManager, initialBalance: AIPanelController.Balance? = nil,
        purchases: AppStorePurchases = .shared
    ) {
        self.license = license
        self.purchases = purchases
        _balance = State(initialValue: initialBalance)
        // The account's own address, so a device asked to confirm it only
        // has to send the code.
        _signInEmail = State(initialValue: license.signInEmailSuggestion ?? license.payload?.email ?? "")
    }

    /// The Mac App Store build sells AI credit through in-app purchase and
    /// shows no license key field, outside checkout or donation link: App
    /// Review Guideline 3.1.1 allows no other way to unlock or pay for
    /// digital content in the app.
    /// https://developer.apple.com/app-store/review/guidelines/#in-app-purchase
    nonisolated static var showsAppStorePacks: Bool {
        #if APP_STORE
        true
        #else
        false
        #endif
    }

    /// The purchase-email restore answers by mailing a license key, and only
    /// the direct download has a field to enter one.
    nonisolated static var showsPurchaseEmailRestore: Bool { !showsAppStorePacks }

    /// A device the server has not seen confirm the account's email gets
    /// the sign-in rows whatever its status: an entitled license there can
    /// still be refused AI and shown no paid balance.
    private var showsActivateSection: Bool {
        if needsSignIn { return true }
        return !license.status.isEntitled || isTrialOrGrace
    }

    private var needsSignIn: Bool {
        license.signInRequired || balance?.verified == false
    }

    private var trimmedSignInEmail: String {
        signInEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Which of the three actions below is in flight — tracked per-button
    /// (rather than one shared flag) so the spinner replaces the label of
    /// the button the user actually pressed instead of appearing as a
    /// separate caption elsewhere on the sheet, easy to miss during the
    /// first request's cold TLS handshake.
    private enum WorkingAction: Equatable {
        case activate, restore, sendCode, signIn
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusCard
                    pendingDeletionBanner
                    signInBanner
                    lowBalanceBanner
                    if showsActivateSection {
                        activateSection
                    }
                    subscribedPlanBanner
                    // Top-up answers 409 while the account waits to be purged.
                    if license.pendingDeletion == nil {
                        addCreditSection
                    }
                    donateSection
                    // The pending-deletion banner already says this, with its date.
                    if let error = license.lastError, error != APIError.accountPendingDeletion {
                        errorLine(error)
                    }
                }
                .padding(16)
            }
            // The usage bars added real height. Content below the fold of a
            // fixed-height sheet reads as hidden rather than scrollable, so
            // the sheet's height is chosen to fit its content, and each wallet
            // legend is capped at `Wallet.shownModelCount` models plus a row
            // for the rest. Banners, the code step and longer texts can need
            // more, and then it scrolls.
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            footer
        }
        .frame(width: 520, height: 760)
        // Attached here rather than to the footer button, which disappears
        // once the deletion signs this Mac out and would take the
        // confirmation down with it.
        .sheet(item: $deletionMode, onDismiss: { deletionEmail = nil }) { mode in
            AccountDeletionView(flow: makeDeletionFlow(mode))
        }
        .task {
            // Pull a subscription already granted to this device (e.g. the
            // post-checkout poll timed out or the app was reopened after paying).
            await license.syncFromBackend()
        }
        #if APP_STORE
        .onChange(of: purchases.creditCount) {
            // The window reloads the license itself; the usage bars here
            // show the new credit without waiting for the next poll.
            Task { await refreshBalance() }
        }
        .onChange(of: purchases.state) {
            // The App Store routes refuse an unconfirmed device; the
            // purchase stays unfinished until the code is confirmed.
            // The refusal can come from a background redeem, so it only
            // marks the sheet; the code is mailed when Send Code is pressed.
            if purchases.state == .problem(.signInRequired) {
                license.markSignInRequired(email: license.payload?.email)
            }
        }
        #endif
        .onChange(of: license.signInEmailSuggestion) {
            if let suggestion = license.signInEmailSuggestion { signInEmail = suggestion }
        }
        .task {
            // Live usage while the sheet stays open, not just a one-time
            // snapshot on appear — polls the same endpoint the AI panel
            // does, at the same cadence, so the usage bars move as tokens
            // are spent elsewhere in the app.
            while !Task.isCancelled {
                await refreshBalance()
                try? await Task.sleep(nanoseconds: 15_000_000_000)
            }
        }
    }

    /// Usage (wallet bars, or the trial quota and per-model estimates from
    /// a server that predates wallets) from the same
    /// `GET /v1/ai/balance` the AI panel footer polls, fetched here too so
    /// this sheet shows the up-to-date breakdown without needing the panel
    /// open, and right after a topup completes.
    ///
    /// Only assigns `balance` on a *successful* fetch (mirrors
    /// `AIPanelController.refreshBalance`) — this sheet polls every
    /// 15s while open, so a single transient failure (a slow network, or the
    /// backend briefly overloaded) used to null out `balance` and blank the
    /// whole three-bar usage section until the next poll succeeded.
    private func refreshBalance() async {
        guard let token = LicenseManager.apiToken(), let backendURL = LicenseManager.backendURL() else { return }
        guard let fetched = await AIPanelController.Balance.fetch(
            token: token, backendURL: backendURL,
            onAccountState: { [license] pending in await license.noteAccountState(pending, answeredFor: token) }
        ), LicenseManager.apiToken() != nil else { return }
        balance = fetched
    }

    private var isTrialOrGrace: Bool {
        switch license.status {
        case .trial, .grace: true
        default: false
        }
    }

    /// True only when Apple Intelligence access is what's active here — a
    /// real license/trial always takes precedence in the status display.
    private var isAppleIntelligenceActive: Bool {
        guard case .none = license.status else { return false }
        return AppleIntelligenceAccess.isGranted && AppleFoundationProvider.isAvailable()
    }

    /// An admin-granted comp entitlement (Pro/Intelligence are no longer
 /// sold,, but remain valid as manually-granted plans) — distinct
    /// from "topup", the plan a device's own token is upgraded to in place
 /// once it buys AI credit (gap-fix), which isn't a subscription at
    /// all and gets its own balance display below instead of this banner.
    private var isSubscribedPaid: Bool {
        if case .active(let plan, _) = license.status, plan != "topup" { return true }
        return false
    }

    private var header: some View {
        HStack {
            Image(systemName: LicenseWording.sheetSystemImage()).accessibilityHidden(true)
            Text(LicenseWording.sheetTitle()).font(.headline)
            Spacer()
            if isAppleIntelligenceActive {
                Label(L("Active"), systemImage: "apple.intelligence")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Label(license.status.shortLabel, systemImage: license.status.systemImage)
                    .font(.caption)
                    .foregroundStyle(license.status.tint)
            }
        }
        .padding(12)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(statusTitle).font(.title3).fontWeight(.semibold)
            Text(statusDetail).font(.callout).foregroundStyle(.secondary)
            // Blank for a legacy trial issued before email became mandatory
            // (`trial_reactivation_required`) — nothing to show until it
            // re-activates with one.
            if let email = license.payload?.email, !email.isEmpty {
                Label(email, systemImage: "envelope")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            (isAppleIntelligenceActive ? Color.green : license.status.tint).opacity(0.10),
            in: RoundedRectangle(cornerRadius: 10)
        )
    }

    private var statusTitle: String {
        if isAppleIntelligenceActive { return L("Active") }
        return switch license.status {
        case .none: LicenseWording.noEntitlementTitle()
        case .trial: L("Free trial")
        case .active(let plan, _): plan == "topup" ? L("AI credit") : L("\(plan.capitalized) plan")
        case .grace: L("Renewal needed")
        case .trialExpired: L("Trial ended")
        case .fallback: L("Fallback mode")
        }
    }

    private var statusDetail: String {
        if isAppleIntelligenceActive { return L("Free with Apple Intelligence — runs entirely on this Mac, no payment needed.") }
        return switch license.status {
        case .none: Self.unlicensedDetail(appStore: Self.showsAppStorePacks)
        case .trial(let days): L("\(days) days left in your trial.")
 // "topup" (gap-fix) has a ~10-year expiry so it keeps
        // authorizing indefinitely — "Active — 3650 days remaining" would
        // read as an obvious bug, not a feature.
        case .active(let plan, let days):
            plan == "topup"
                ? Self.topupStatusDetail(pendingDeletion: license.pendingDeletion != nil)
                : L("Active — \(days) days remaining.")
        case .grace(_, let over): L("Expired \(over) days ago. You're in the grace period — renew soon.")
        case .trialExpired: Self.trialEndedDetail(appStore: Self.showsAppStorePacks)
        case .fallback(let version): L("Running local-only features of \(version). AI is off.")
        }
    }

    /// The App Store build offers no license key, so its text does not
    /// mention one.
    static func unlicensedDetail(appStore: Bool) -> String {
        appStore
            ? L("Sign in with your email address. A new address starts a free trial.")
            : L("Sign in with your email address, or enter a license key. A new address starts a free trial.")
    }

    static func trialEndedDetail(appStore: Bool) -> String {
        appStore
            ? L("Your free trial has ended. Add AI credit below to keep using AI.")
            : L("Your free trial has ended. Add AI credit below, or activate a license key, to keep using AI.")
    }

    /// Add Credit is hidden while a deletion is pending, so the card does
    /// not point to it then.
    static func topupStatusDetail(pendingDeletion: Bool) -> String {
        pendingDeletion ? L("Pay-as-you-go AI credit.") : L("Pay-as-you-go — top up any time below.")
    }

    private var activateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LicenseWording.signInSectionTitle()).font(.subheadline).fontWeight(.semibold)
            #if !APP_STORE
            HStack {
                TextField(L("License key"), text: $key)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                Button {
                    beginWork(.activate)
                    Task { await finishWork { await license.activate(key: key.trimmingCharacters(in: .whitespaces)) } }
                } label: {
                    workingLabel(L("Activate"), while: .activate)
                }
                .buttonStyle(.borderedProminent)
                .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || working != nil)
            }
            // Restore a Paddle purchase by the email used at checkout — the
 // fallback when the checkout didn't bind this device.
            HStack {
                TextField(L("Purchase email"), text: $restoreEmail)
                    .textFieldStyle(.roundedBorder)
                Button {
                    beginWork(.restore)
                    Task { await finishWork { await license.restorePurchase(email: restoreEmail.trimmingCharacters(in: .whitespaces)) } }
                } label: {
                    workingLabel(L("Restore Purchase"), while: .restore)
                }
                .disabled(restoreEmail.trimmingCharacters(in: .whitespaces).isEmpty || working != nil)
            }
            #endif
            signInRows
            // Apple Intelligence access is additional, not a replacement
            // for the cloud trial the sign-in starts: a Mac that has it
            // still needs a way to reach cloud AI, so this offers the free
            // local option alongside it rather than hiding it.
            if case .none = license.status, AppleFoundationProvider.isAvailable(), !isAppleIntelligenceActive {
                HStack {
                    Button {
                        AppleIntelligenceAccess.grant()
                    } label: {
                        Label(L("Use Free On-Device Instead"), systemImage: "apple.intelligence")
                    }
                    Text(L("This Mac supports Apple Intelligence — skip the trial and run AI on-device for free."))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// One email field, then the mailed code. Confirming the code binds this
    /// Mac to the account for that address, or starts a trial for an address
    /// the server has not seen, so it replaces the separate trial row. The
    /// code field takes any length and ignores spaces and dashes; the server
    /// decides whether the code is right.
    @ViewBuilder
    private var signInRows: some View {
        switch license.signInStep {
        case .email:
            HStack {
                TextField(L("Email"), text: $signInEmail)
                    .textFieldStyle(.roundedBorder)
                Button {
                    beginWork(.sendCode)
                    Task { await finishWork { await license.sendSignInCode(email: trimmedSignInEmail) } }
                } label: {
                    workingLabel(L("Send Code"), while: .sendCode)
                }
                .disabled(working != nil || !trimmedSignInEmail.contains("@"))
            }
            Text(L("A sign-in code is emailed to this address. A new address starts a free trial."))
                .font(.caption2).foregroundStyle(.secondary)
        case .code(let email):
            Text(L("Enter the code sent to \(email)."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField(L("Code"), text: $signInCode)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                Button {
                    beginWork(.signIn)
                    Task { await finishWork { await signIn(email: email) } }
                } label: {
                    workingLabel(L("Sign In"), while: .signIn)
                }
                .buttonStyle(.borderedProminent)
                .disabled(working != nil || LicenseManager.signInCodeDigits(signInCode).isEmpty)
            }
            if let terms = LicenseWording.trialTerms(
                days: license.signInCodeResponse?.trialDays, unlocks: license.signInCodeResponse?.trialUnlocks
            ) {
                Text(terms).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button(L("Send a New Code")) {
                    beginWork(.sendCode)
                    Task { await finishWork { await license.sendSignInCode(email: email) } }
                }
                Button(L("Use a Different Email")) {
                    signInEmail = email
                    signInCode = ""
                    license.changeSignInEmail()
                }
            }
            .buttonStyle(.link)
            .font(.caption)
            .disabled(working != nil)
        }
    }

    private func signIn(email: String) async {
        await license.signIn(email: email, code: signInCode)
        guard license.lastError == nil else { return }
        signInCode = ""
        await refreshBalance()
        #if APP_STORE
        // A purchase refused before the sign-in is still unfinished. The
        // window redeems it when the status changes, which a device that
        // keeps its plan never does.
        await purchases.redeemUnfinished()
        #endif
    }

    /// Shown while the server reports that this device has not confirmed
    /// the account's email. Until then the server shows it no paid balance,
    /// so the usage bars below would read as empty.
    @ViewBuilder
    private var signInBanner: some View {
        if needsSignIn, license.signInStep == .email, license.status != .none {
            Label(L("Confirm your email with a sign-in code to use this account's AI credit on this Mac."), systemImage: "envelope.badge")
                .font(.callout)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// A button label that swaps for an inline spinner while `action` is the
    /// one running, so the loading state sits exactly where the user is
    /// already looking instead of a separate caption elsewhere on the sheet.
    @ViewBuilder
    private func workingLabel(_ text: String, while action: WorkingAction) -> some View {
        if working == action {
            ProgressView().controlSize(.small)
        } else {
            Text(text)
        }
    }

    /// Shown only for an admin-granted comp plan; no plan is sold any more.
    /// It names no tier, because "Pro" is also the name of a credit pack in
    /// the store, and it does not say "subscribed", because nothing renews.
    @ViewBuilder
    private var subscribedPlanBanner: some View {
        if isSubscribedPaid {
            Label(L("Your account includes a complimentary plan."), systemImage: "checkmark.seal.fill")
                .font(.caption).foregroundStyle(.green)
        }
    }

    /// The only top-up amounts offered. The server accepts any amount from its
    /// configured minimum, but checkout is sold as these fixed packs.
    static let topupPresetsCents = [499, 999, 1999, 4999, 9999]

    /// Pay-as-you-go AI credit as fixed packs. Tapping a pack opens its
    /// checkout immediately, mirroring the old single-tap "Subscribe" button.
    private var addCreditSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Add AI credit")).font(.subheadline).fontWeight(.semibold)
            Text(LicenseWording.creditNote(Self.showsAppStorePacks))
                .font(.caption).foregroundStyle(.secondary)

            usageBreakdown

            #if APP_STORE
            AppStoreCreditSection(purchases: purchases)
            // Credit belongs to the account. StoreKit does not give back a
            // consumable that is finished, so signing in is what restores it.
            // https://developer.apple.com/documentation/storekit/transaction/all
            if showsActivateSection {
                Text(L("Already bought credit? Sign in with the same email address."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            #else
            HStack(spacing: 6) {
                ForEach(Self.topupPresetsCents, id: \.self) { cents in
                    Button(Self.formattedUSD(cents)) { startTopup(amountCents: cents) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isAddingCredit || license.isAwaitingTopup)
                }
            }

            if isAddingCredit || license.isAwaitingTopup {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text(license.isAwaitingTopup ? L("Waiting for payment…") : L("Opening checkout…"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            #endif
        }
        .padding(10)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    /// A status bar for the low-balance signal (`balance.lowBalance`, `main.rs
    /// ai_balance` — true once the balance drops below the admin-configured
    /// minimum top-up): shown prominently near the top of the sheet, not
    /// buried in `usageBreakdown`, so it reads as a real heads-up rather than
    /// just another usage figure.
    @ViewBuilder
    private var lowBalanceBanner: some View {
        if let balance, balance.lowBalance {
            Label(L("Your balance is running low — add more credit to keep using AI."), systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Every usage bar together, with room for a legend the AI panel footer
    /// lacks. A server that sends `wallets` gets one bar per wallet, split by
    /// model. A server that predates wallets gets the trial quota bar (frozen
    /// once a trial converts), the total budget used, and one bar per
    /// selectable model sized against lifetime top-up credit (0/0 for an
    /// account that has never topped up).
    @ViewBuilder
    private var usageBreakdown: some View {
        if let balance {
            VStack(alignment: .leading, spacing: 10) {
                if let totalUsed = balance.totalTokensUsed {
                    Text(L("Used so far: \(totalUsed.formatted(.number.notation(.compactName))) tokens"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if balance.wallets.isEmpty {
                    trialUsageRow(balance.tokenQuota)
                    if let totalBudgetUsedPercent = balance.totalBudgetUsedPercent {
                        totalBudgetUsageRow(totalBudgetUsedPercent)
                    }
                    ForEach(balance.models) { model in
                        modelUsageRow(model)
                    }
                } else {
                    // A server that sends wallets measures per-model usage
                    // directly, so these bars replace the rows below, whose
                    // per-model figures are estimated from lifetime credit.
                    ForEach(balance.wallets) { wallet in
                        WalletUsageBar(wallet: wallet, showsLegend: true)
                    }
                }
            }
        }
    }

    /// One combined %, unlike `modelUsageRow` below (each bar priced at a
    /// *different* model's own selling rate) — mixing flash+pro usage makes
    /// those individually misleading about how much of the account's actual
    /// credit is left, since every model draws down this same shared balance.
    private func totalBudgetUsageRow(_ percent: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(L("Total budget used")).font(.caption).fontWeight(.medium)
                Spacer()
                Text(verbatim: "\(percent.formatted(.number.precision(.fractionLength(1))))%")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            ProgressView(value: percent, total: 100)
                .tint(percent >= 90 ? .red : nil)
        }
    }

    private func trialUsageRow(_ quota: AIPanelController.Balance.TokenQuota) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(L("Free trial")).font(.caption).fontWeight(.medium)
                Spacer()
                Text(quota.limit > 0
                    ? L("\(quota.used)/\(quota.limit) tokens")
                    : L("\(quota.used) tokens (unlimited)"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if quota.limit > 0 {
                ProgressView(value: Double(quota.used), total: Double(quota.limit))
            }
        }
    }

    private func modelUsageRow(_ model: AIPanelController.Balance.Model) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(model.name).font(.caption).fontWeight(.medium)
                Text(model.providerName).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(L("\(model.tokensUsed.formatted(.number.notation(.compactName)))/\(model.tokensTotal.formatted(.number.notation(.compactName))) tokens"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            ProgressView(value: Double(model.tokensUsed), total: Double(max(model.tokensTotal, 1)))
        }
    }

    /// Whole cents as a dollar price with two decimals, e.g. 499 as "$4.99".
    static func formattedUSD(_ cents: Int) -> String {
        "$\(cents / 100).\(String(format: "%02d", cents % 100))"
    }

    /// Opens a Paddle checkout for `amountCents` and starts polling for the
    /// webhook to land (`LicenseManager.awaitTopup`). Unlike Subscribe's
    /// checkout URL (known ahead of time from `/v1/pricing`), the topup URL
    /// only exists after this network round-trip, so `beginAwaitingTopup`
    /// can't run before it the way Subscribe's does — `isAddingCredit` gives
    /// the instant tap feedback in the meantime.
    private func startTopup(amountCents: Int) {
        isAddingCredit = true
        Task {
            defer { isAddingCredit = false }
            guard let url = await license.startTopup(amountCents: amountCents) else { return }
            NSWorkspace.shared.open(url)
            license.beginAwaitingTopup()
            Task {
                await license.awaitTopup()
                await refreshBalance()
            }
        }
    }

 /// a plain external link, no in-app payment flow — purely a
    /// goodwill/support option, independent of AI credit/usage entirely.
    private var donateSection: some View {
        HStack {
            #if APP_STORE
            Text(L("Questions or ideas? Join the BerryDB community."))
                .font(.caption).foregroundStyle(.secondary)
            #else
            Text(L("Enjoying BerryDB? Support the project."))
                .font(.caption).foregroundStyle(.secondary)
            #endif
            Spacer()
            Button(L("Telegram")) {
                NSWorkspace.shared.open(URL(string: "https://t.me/berryecosystem")!)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            #if !APP_STORE
            Button(L("Donate")) {
                NSWorkspace.shared.open(URL(string: "https://ko-fi.com/dautay")!)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            #endif
        }
        .padding(10)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Shown while the server reports this account as scheduled for
    /// deletion, with the way back.
    @ViewBuilder
    private var pendingDeletionBanner: some View {
        if let pending = license.pendingDeletion {
            HStack(alignment: .firstTextBaseline) {
                Label(
                    pending.purgeAt.map { L("This account is scheduled for deletion on \(accountDeletionDateText($0)).") }
                        ?? L("This account is scheduled for deletion."),
                    systemImage: "trash"
                )
                .font(.callout)
                .foregroundStyle(.orange)
                Spacer()
                Button(L("Cancel Deletion…")) { deletionMode = .cancel }
                    .controlSize(.small)
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Deleting needs the email the server mails the code to, and a token
    /// to authorize the request.
    private var canDeleteAccount: Bool {
        guard let email = license.payload?.email, !email.isEmpty else { return false }
        return license.pendingDeletion == nil && LicenseManager.storedToken() != nil
    }

    private func signOut() {
        license.clear()
        balance = nil
        AppleIntelligenceAccess.revoke()
    }

    private func makeDeletionFlow(_ mode: AccountDeletionFlow.Mode) -> AccountDeletionFlow {
        AccountDeletionFlow(
            mode: mode,
            email: deletionEmail ?? signInCodeEmail ?? license.payload?.email ?? "",
            client: LicenseClient(baseURL: LicenseManager.backendURL()),
            token: { LicenseManager.storedToken() },
            markPending: { [license] purgeAt in license.markPendingDeletion(purgeAt: purgeAt) },
            resync: { [license] in await license.resyncAfterRestoredAccount() },
            isSignedIn: { [license] in license.canSignOut }
        )
    }

    /// The address on the code step, which is the account a refused
    /// sign-in names.
    private var signInCodeEmail: String? {
        if case .code(let email) = license.signInStep { return email }
        return nil
    }

    /// `account_unavailable` is what the sign-in, trial and device lookups
    /// answer for an account pending deletion, so the line carries the way
    /// to cancel it, which the footer offers only while signed out. The
    /// request-code step gets it as well as the code step.
    @ViewBuilder
    private func errorLine(_ error: String) -> some View {
        let offer = accountUnavailableOffer(error: error, step: license.signInStep, typedEmail: signInEmail)
        HStack(alignment: .firstTextBaseline) {
            Label(
                offer?.message ?? licenseErrorMessage(error),
                systemImage: "exclamationmark.circle"
            )
            .font(.callout)
            .foregroundStyle(.red)
            // Reported: no way to copy this text to report a bug — Label
            // isn't selectable by default.
            .textSelection(.enabled)
            if let offer {
                Spacer()
                Button(L("Cancel a Pending Deletion…")) {
                    deletionEmail = offer.cancelEmail
                    deletionMode = .cancel
                }
                .controlSize(.small)
                .disabled(offer.cancelEmail == nil)
            }
        }
    }

    private var footer: some View {
        HStack {
            if license.canSignOut || AppleIntelligenceAccess.isGranted {
                Button(role: .destructive) {
                    signOut()
                } label: {
                    Label(L("Sign Out"), systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
            if canDeleteAccount {
                Button(L("Delete Account…")) { deletionMode = .delete }
                    .buttonStyle(.link)
                    .font(.caption)
            } else if !license.canSignOut {
                Button(L("Cancel a Pending Deletion…")) { deletionMode = .cancel }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            Spacer()
            Button(L("Done")) { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(12)
    }

    /// Runs on the button tap's own call stack, before the `Task` that does
    /// the actual work is even created — so the spinner/disabled state (both
    /// driven by `working`) shows up instantly regardless of how busy the
    /// MainActor is at that moment. Setting `working` *inside* an `async`
    /// function that's only reached via `Task { await ... }` (the previous
    /// shape here) delays it by however long that Task waits for its turn —
    /// under MainActor congestion the click looks like it did nothing, which
 /// reads as "needs multiple clicks" (see the AI
    /// composer's admitSend/beginTurn split for the same fix applied there).
    private func beginWork(_ which: WorkingAction) {
        working = which
    }

    private func finishWork(_ action: @escaping () async -> Void) async {
        await action()
        working = nil
        if license.lastError == nil { key = "" }
    }
}
