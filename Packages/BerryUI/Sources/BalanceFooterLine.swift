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
    /// leaves out what the line is about. Other expired trials stay on the
    /// License sheet only: a red bar above a healthy credit row reads as AI
    /// being blocked.
    static func detailWallets(of balance: Balance, now: Date = Date()) -> [Balance.Wallet] {
        let live = Balance.Wallet.footerWallets(balance.wallets, now: now)
        guard let primary = balance.primaryWallet(now: now), !live.contains(primary) else { return live }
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
        } else if WalletUsageBar.isOverdrawn(wallet) || wallet.level == .exhausted {
            parts.append(WalletUsageBar.levelDescription(.exhausted))
        } else {
            if wallet.limit > 0 { parts.append(Self.tokensLeft(wallet.limit - wallet.used)) }
            if let expiresAt = wallet.expiresAt {
                parts.append(WalletUsageBar.expiryText(expiresAt, now: now))
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func tokensLeft(_ count: Int) -> String {
        L("\(max(count, 0).formatted(.number.notation(.compactName))) tokens left")
    }
}
