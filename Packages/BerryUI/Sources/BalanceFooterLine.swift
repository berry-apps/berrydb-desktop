import SwiftUI

/// The AI panel's one-line usage summary: the balance that gates the next
/// turn, coloured by its level. The full wallet bars and the per-model
/// estimates sit in a popover behind it, so the prompt keeps its room.
struct BalanceFooterLine: Equatable {
    typealias Balance = AIPanelController.Balance

    let text: String
    /// Full figures behind the line, including an overdrawn wallet's true
    /// usage, which the line itself replaces with "Used up".
    let tooltip: String?
    let indicator: Color
    let showsLowBalance: Bool

    /// The line's tooltip. A low balance puts its warning first and keeps the
    /// figures under it.
    var help: String {
        guard showsLowBalance else { return tooltip ?? "" }
        return ([L("Your balance is running low — add more credit soon.")] + [tooltip].compactMap { $0 })
            .joined(separator: "\n")
    }

    init(balance: Balance?, now: Date = Date()) {
        guard let balance else {
            self.init(text: L("Loading usage…"), tooltip: nil, indicator: .gray, showsLowBalance: false)
            return
        }
        let credit = L("$\(String(format: "%.2f", Double(balance.balanceMicros) / 1_000_000)) credit")
        if let wallet = balance.primaryWallet(now: now) {
            let text = switch wallet.kind {
            case .trial: Self.trialText(wallet, now: now)
            case .paid: credit
            }
            self.init(
                text: text, tooltip: WalletUsageBar.tooltip(of: wallet, now: now),
                indicator: WalletUsageBar.indicatorColor(of: wallet, now: now),
                showsLowBalance: wallet.kind == .paid && balance.lowBalance
            )
        } else if balance.plan == "trial" {
            // A server that predates `wallets` reports the trial as `tokenQuota`.
            let quota = balance.tokenQuota
            var parts = [L("Free trial")]
            if quota.isExhausted {
                parts.append(L("Used up"))
            } else if quota.limit > 0 {
                parts.append(Self.tokensLeft(quota.limit - quota.used))
            }
            self.init(
                text: parts.joined(separator: " · "),
                tooltip: quota.limit > 0 ? L("\(quota.used)/\(quota.limit) tokens") : nil,
                indicator: quota.isExhausted ? .red : .green, showsLowBalance: false
            )
        } else {
            self.init(
                text: credit, tooltip: nil,
                indicator: balance.isExhausted ? .red : balance.lowBalance ? .yellow : .green,
                showsLowBalance: balance.lowBalance
            )
        }
    }

    /// The wallets the details popover draws: the live ones, plus the wallet
    /// the line names when that is an expired trial, so the popover never
    /// leaves out what the line is about. Other expired or spent trials stay
    /// on the License sheet only: a red bar above a healthy credit row reads
    /// as AI being blocked.
    static func detailWallets(of balance: Balance, now: Date = Date()) -> [Balance.Wallet] {
        let primary = balance.primaryWallet(now: now)
        let live = Balance.Wallet.footerWallets(balance.wallets, now: now)
            .filter { $0.kind != .trial || !$0.isSpent || $0 == primary }
        guard let primary, !live.contains(primary) else { return live }
        return [primary] + live
    }

    /// False for a server that predates `wallets` and sends no models, where
    /// the popover would open empty.
    static func hasDetails(_ balance: Balance, now: Date = Date()) -> Bool {
        !detailWallets(of: balance, now: now).isEmpty || !balance.models.isEmpty
    }

    private init(text: String, tooltip: String?, indicator: Color, showsLowBalance: Bool) {
        self.text = text
        self.tooltip = tooltip
        self.indicator = indicator
        self.showsLowBalance = showsLowBalance
    }

    private static func trialText(_ wallet: Balance.Wallet, now: Date) -> String {
        var parts = [WalletUsageBar.title(of: wallet)]
        if let expiresAt = wallet.expiresAt, wallet.isExpired(now: now) {
            parts.append(WalletUsageBar.expiryText(expiresAt, now: now))
        } else if wallet.isSpent {
            parts.append(WalletUsageBar.levelDescription(.exhausted))
        } else {
            if wallet.limit > 0 { parts.append(Self.left(wallet.limit - wallet.used, in: wallet.unit)) }
            if let expiresAt = wallet.expiresAt {
                parts.append(WalletUsageBar.expiryText(expiresAt, now: now))
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func tokensLeft(_ count: Int) -> String {
        L("\(max(count, 0).formatted(.number.notation(.compactName))) tokens left")
    }

    private static func left(_ amount: Int, in unit: Balance.Wallet.Unit) -> String {
        switch unit {
        case .tokens: tokensLeft(amount)
        case .microUSD: L("\(WalletUsageBar.formatted(max(amount, 0), in: .microUSD)) left")
        }
    }
}

/// The footer under the AI prompt: `BalanceFooterLine`, the details popover
/// behind it and the model picker, on one line. Full wallet bars and a token
/// estimate per model stacked under the prompt took several rows of a panel
/// that is often narrow, so they sit in the popover. Its own view, compared
/// by `==`, so the panel's `body` running per streamed token does not
/// rebuild it while the balance and the selected model stay the same.
struct AIUsageFooter: View, Equatable {
    typealias Balance = AIPanelController.Balance

    let balance: Balance?
    @Binding var selectedModel: String
    /// The selection when the panel built this view, so `==` sees a change
    /// made elsewhere; reading through the binding would give both sides the
    /// current value.
    private let shownModel: String
    @State private var showsDetails = false

    init(balance: Balance?, selectedModel: Binding<String>) {
        self.balance = balance
        _selectedModel = selectedModel
        shownModel = selectedModel.wrappedValue
    }

    nonisolated static func == (lhs: AIUsageFooter, rhs: AIUsageFooter) -> Bool {
        lhs.balance == rhs.balance && lhs.shownModel == rhs.shownModel
    }

    var body: some View {
        let line = BalanceFooterLine(balance: balance)
        HStack(spacing: 6) {
            Button { showsDetails.toggle() } label: {
                HStack(spacing: 4) {
                    Circle().fill(line.indicator).frame(width: 6, height: 6)
                    Text(line.text)
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if line.showsLowBalance {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityLabel(L("Your balance is running low — add more credit soon."))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!(balance.map { BalanceFooterLine.hasDetails($0) } ?? false))
            .help(line.help)
            .accessibilityHint(L("Shows usage details"))
            .popover(isPresented: $showsDetails, arrowEdge: .top) {
                if let balance {
                    details(balance)
                }
            }
            Spacer(minLength: 4)
            modelPicker
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }

    /// Every selectable model, for every account type: a trial draws on the
    /// same models as a paid account. Laid out before the line at the
    /// panel's 300 pt minimum width, so the line's text truncates instead of
    /// the picker shrinking.
    @ViewBuilder
    private var modelPicker: some View {
        if let models = balance?.models, !models.isEmpty {
            // The collapsed picker shows only the selected item's text, not
            // its section, so each item carries the label that names the
            // provider when another provider offers a model with the same name.
            Picker("", selection: $selectedModel) {
                Text(L("Default model")).tag("")
                ForEach(Balance.groupedByProvider(models)) { group in
                    Section(group.name) {
                        ForEach(group.models) { model in
                            Text(Balance.Model.label(for: model, in: models)).tag(model.id)
                        }
                    }
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 140)
            .layoutPriority(1)
        }
    }

    /// Each wallet with its per-model legend, then every selectable model's
    /// estimated tokens remaining, so models can be compared before picking
    /// one.
    private func details(_ balance: Balance) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(BalanceFooterLine.detailWallets(of: balance)) { wallet in
                WalletUsageBar(wallet: wallet, showsLegend: true, capsOverflow: true)
            }
            if !balance.models.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Estimated tokens left by model"))
                        .font(.caption2).fontWeight(.medium)
                    ForEach(balance.models) { model in
                        HStack {
                            Text(Balance.Model.label(for: model, in: balance.models))
                            Spacer()
                            Text(verbatim: "~" + model.tokensRemaining.formatted(.number.notation(.compactName)))
                                .monospacedDigit()
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 280)
    }
}
