import Foundation
import SwiftUI
import Testing

@testable import BerryUI

/// `AIPanelController.Balance.isExhausted` — reported: a "pro" plan account
/// with an admin `token_budget` override (`check_ai_allowance`'s
/// `budget_override.is_some()` fallback) kept showing the quota-exhausted
/// banner forever, even though chat kept working. Verified against real
/// account data: `tan@tan.com`, plan "pro", `token_budget=1_000_000`,
/// `used=67_430` (plenty of headroom, so the backend's `Ok(false)` path let
/// every turn through) but `balance_micros=0` (a comped key, never topped
/// up for real). `isExhausted` used to key off `plan == "trial"` alone, so
/// this exact non-trial-but-overridden shape read as `balanceMicros <= 0`
/// unconditionally, ignoring the healthy token budget entirely.
@Suite("AIPanelController.Balance.isExhausted")
struct AIPanelControllerBalanceTests {
    private func makeBalance(
        plan: String, used: Int, limit: Int, balanceMicros: Int, quotaFallbackActive: Bool
    ) -> AIPanelController.Balance {
        AIPanelController.Balance(
            plan: plan,
            tokenQuota: .init(used: used, limit: limit),
            balanceMicros: balanceMicros,
            totalTokensUsed: nil,
            lowBalance: false,
            totalBudgetUsedPercent: nil,
            models: [],
            quotaFallbackActive: quotaFallbackActive
        )
    }

    @Test func aNonTrialPlanWithAnAdminOverrideAndHeadroomIsNotExhaustedEvenAtZeroBalance() {
        // The exact reported shape, real numbers.
        let balance = makeBalance(plan: "pro", used: 67_430, limit: 1_000_000, balanceMicros: 0, quotaFallbackActive: true)
        #expect(!balance.isExhausted)
    }

    @Test func aNonTrialPlanWithAnAdminOverrideIsExhaustedOnceBothTheQuotaAndTheBalanceAreGone() {
        let balance = makeBalance(plan: "pro", used: 1_000_000, limit: 1_000_000, balanceMicros: 0, quotaFallbackActive: true)
        #expect(balance.isExhausted)
    }

    @Test func aNonTrialPlanWithAnAdminOverrideFallsThroughToBalanceOnceTheQuotaIsSpent() {
        let balance = makeBalance(plan: "pro", used: 1_000_000, limit: 1_000_000, balanceMicros: 5_000, quotaFallbackActive: true)
        #expect(!balance.isExhausted)
    }

    @Test func plainPayAsYouGoWithNoFallbackIsExhaustedPurelyByBalanceRegardlessOfTokenQuota() {
        let balance = makeBalance(plan: "topup", used: 0, limit: 0, balanceMicros: 0, quotaFallbackActive: false)
        #expect(balance.isExhausted)
    }

    @Test func plainPayAsYouGoWithNoFallbackIsNotExhaustedWithAPositiveBalance() {
        let balance = makeBalance(plan: "topup", used: 0, limit: 0, balanceMicros: 5_000, quotaFallbackActive: false)
        #expect(!balance.isExhausted)
    }

    @Test func aTrialAccountIsExhaustedOnceBothTheQuotaAndTheBalanceAreGone() {
        let balance = makeBalance(plan: "trial", used: 50_000, limit: 50_000, balanceMicros: 0, quotaFallbackActive: true)
        #expect(balance.isExhausted)
    }
}

extension AIPanelControllerBalanceTests {
    /// The `wallets` array of `GET /v1/ai/balance`: one entry per wallet the
    /// account has (trial, paid), each with its usage split by model.
    @Suite("AIPanelController.Balance wallets")
    struct Wallets {
        private typealias Balance = AIPanelController.Balance
        private typealias Wallet = AIPanelController.Balance.Wallet

        /// A response from a server that sends `wallets`, the sample shape the
        /// field is specified with.
        private static let walletsJSON = """
            {"wallets":[
             {"kind":"trial","unit":"tokens","limit":1000000,"used":850000,"level":"warning","expires_at":1798761600,
              "models":[{"id":"openai/gpt-4o","name":"GPT-4o","provider_name":"OpenAI","tokens":600000,"sell_micros":0},
                        {"id":"google/gemini-2.5-flash","name":"Gemini 2.5 Flash","provider_name":"Google","tokens":200000,"sell_micros":0}],
              "untracked":50000},
             {"kind":"paid","unit":"micro_usd","limit":10000000,"used":2500000,"level":"ok",
              "models":[{"id":"openai/gpt-4o","name":"GPT-4o","provider_name":"OpenAI","tokens":120000,"sell_micros":2000000}],
              "untracked":500000}
            ]}
            """

        /// A response from a server that predates `wallets`.
        private static let legacyJSON = """
            {"plan":"topup","token_quota":{"used":50000,"limit":50000},"balance_micros":7500000,
             "total_tokens_used":180000,"low_balance":true,"total_budget_used_percent":25.0,
             "quota_fallback_active":false,
             "models":[{"id":"openai/gpt-4o","name":"GPT-4o","provider_id":"openai","provider_name":"OpenAI",
                        "tokens_remaining":300000,"tokens_total":400000,"tokens_used":100000}]}
            """

        private static func object(_ json: String) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }

        private static func wallet(used: Int, limit: Int, models: [Int], untracked: Int) -> Wallet {
            Wallet(
                kind: .trial, unit: .tokens, limit: limit, used: used, level: .exhausted, expiresAt: nil,
                models: models.enumerated().map { index, tokens in
                    Balance.WalletModel(id: "p/m\(index)", name: "M\(index)", providerName: "P", tokens: tokens, sellMicros: 0)
                },
                untracked: untracked
            )
        }

        @Test func decodesBothWalletsFromFixture() throws {
            let wallets = Balance.parseWallets(try Self.object(Self.walletsJSON)["wallets"])
            #expect(wallets.count == 2)

            let trial = try #require(wallets.first)
            #expect(trial.kind == .trial)
            #expect(trial.unit == .tokens)
            #expect(trial.limit == 1_000_000)
            #expect(trial.used == 850_000)
            #expect(trial.level == .warning)
            #expect(trial.expiresAt == Date(timeIntervalSince1970: 1_798_761_600))
            #expect(trial.untracked == 50_000)
            #expect(trial.models == [
                Balance.WalletModel(id: "openai/gpt-4o", name: "GPT-4o", providerName: "OpenAI", tokens: 600_000, sellMicros: 0),
                Balance.WalletModel(id: "google/gemini-2.5-flash", name: "Gemini 2.5 Flash", providerName: "Google", tokens: 200_000, sellMicros: 0),
            ])
            #expect(trial.models.map(trial.value(of:)) == [600_000, 200_000])

            let paid = try #require(wallets.last)
            #expect(paid.kind == .paid)
            #expect(paid.unit == .microUSD)
            #expect(paid.limit == 10_000_000)
            #expect(paid.used == 2_500_000)
            #expect(paid.level == .ok)
            #expect(paid.expiresAt == nil)
            #expect(paid.untracked == 500_000)
            #expect(paid.models.map(paid.value(of:)) == [2_000_000])
        }

        @Test func dropsAWalletWithAnUnknownKindUnitOrLevel() throws {
            let entries: [[String: Any]] = [
                ["kind": "gift", "unit": "tokens", "limit": 1, "used": 0, "level": "ok", "models": [], "untracked": 0],
                ["kind": "paid", "unit": "credits", "limit": 1, "used": 0, "level": "ok", "models": [], "untracked": 0],
                ["kind": "paid", "unit": "micro_usd", "limit": 1, "used": 0, "level": "critical", "models": [], "untracked": 0],
                ["kind": "paid", "unit": "micro_usd", "limit": 1, "used": 0, "level": "ok", "models": [], "untracked": 0],
            ]
            let wallets = Balance.parseWallets(entries)
            #expect(wallets.map(\.kind) == [.paid])
        }

        @Test func keepsTheFirstWalletOfARepeatedKind() {
            let entries: [[String: Any]] = [
                ["kind": "paid", "unit": "micro_usd", "limit": 10, "used": 1, "level": "ok", "models": [], "untracked": 0],
                ["kind": "trial", "unit": "tokens", "limit": 5, "used": 0, "level": "ok", "models": [], "untracked": 0],
                ["kind": "paid", "unit": "micro_usd", "limit": 20, "used": 2, "level": "warning", "models": [], "untracked": 0],
            ]
            let wallets = Balance.parseWallets(entries)
            #expect(wallets.map(\.kind) == [.paid, .trial])
            #expect(wallets.first?.limit == 10)
        }

        @Test func expiryReadsExpiredOncePast() {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let day = Date(timeIntervalSince1970: 1_798_761_600).formatted(date: .abbreviated, time: .omitted)
            #expect(WalletUsageBar.expiryText(Date(timeIntervalSince1970: 1_798_761_600), now: now) == L("Expired \(day)"))
            let later = Date(timeIntervalSince1970: 1_900_000_000)
            let laterDay = later.formatted(date: .abbreviated, time: .omitted)
            #expect(WalletUsageBar.expiryText(later, now: now) == L("Expires \(laterDay)"))
        }

        @Test func levelMapsToColor() {
            #expect(WalletUsageBar.color(for: .ok) == .green)
            #expect(WalletUsageBar.color(for: .warning) == .yellow)
            #expect(WalletUsageBar.color(for: .exhausted) == .red)
        }

        @Test func segmentFractionsNeverExceedTheBar() {
            // An overflowed trial: `used` is past `limit`.
            let overflowed = Self.wallet(used: 1_000_200, limit: 1_000_000, models: [700_100, 250_000], untracked: 50_100)
            let fractions = Wallet.segmentFractions(of: overflowed)
            #expect(fractions.count == 3)
            #expect(fractions.allSatisfy { $0 >= 0 })
            #expect(fractions.reduce(0, +) <= 1)
            #expect(abs(fractions[0] - 700_100.0 / 1_000_200.0) < 1e-9)
        }

        @Test func segmentFractionsUseTheLimitWhenUnderIt() {
            let wallet = Self.wallet(used: 500, limit: 1_000, models: [300, 100], untracked: 100)
            #expect(Wallet.segmentFractions(of: wallet) == [0.3, 0.1, 0.1])
        }

        @Test func segmentFractionsOfAnEmptyWalletAreZero() {
            let wallet = Self.wallet(used: 0, limit: 0, models: [0], untracked: 0)
            #expect(Wallet.segmentFractions(of: wallet) == [0, 0])
        }

        private static func expiring(_ expiresAt: Date?, level: Wallet.Level = .exhausted) -> Wallet {
            Wallet(kind: .trial, unit: .tokens, limit: 100, used: 10, level: level, expiresAt: expiresAt, models: [], untracked: 0)
        }

        @Test func aTrialPastItsExpiryIsExpired() {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            #expect(Self.expiring(now.addingTimeInterval(-60)).isExpired(now: now))
            #expect(Self.expiring(now).isExpired(now: now))
        }

        @Test func aTrialBeforeItsExpiryIsNotExpired() {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            #expect(!Self.expiring(now.addingTimeInterval(60)).isExpired(now: now))
        }

        @Test func aWalletWithoutExpiryNeverExpires() {
            #expect(!Self.expiring(nil).isExpired(now: .distantFuture))
        }

        @Test func theFooterOmitsAnExpiredTrialButKeepsTheOthers() {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let expiredTrial = Self.expiring(now.addingTimeInterval(-60))
            let paid = Wallet(kind: .paid, unit: .microUSD, limit: 10, used: 1, level: .ok, expiresAt: nil, models: [], untracked: 0)
            #expect(Wallet.footerWallets([expiredTrial, paid], now: now) == [paid])
            let liveTrial = Self.expiring(now.addingTimeInterval(60))
            #expect(Wallet.footerWallets([liveTrial, paid], now: now) == [liveTrial, paid])
        }

        @Test func anExpiredWalletIsDrawnNeutralInsteadOfByLevel() {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            #expect(WalletUsageBar.indicatorColor(of: Self.expiring(now.addingTimeInterval(-60)), now: now) == .gray)
            #expect(!WalletUsageBar.isDimmed(Self.expiring(nil, level: .exhausted), now: now))
            #expect(WalletUsageBar.isDimmed(Self.expiring(now.addingTimeInterval(-60)), now: now))
            // Spent but not expired: the server's level colour stays.
            #expect(WalletUsageBar.indicatorColor(of: Self.expiring(now.addingTimeInterval(60)), now: now) == .red)
            #expect(WalletUsageBar.indicatorColor(of: Self.expiring(nil, level: .warning), now: now) == .yellow)
        }

        @Test func sixModelsGroupIntoTheTopFourAndOther() {
            let wallet = Self.wallet(used: 2_100, limit: 3_000, models: [600, 500, 400, 300, 200, 100], untracked: 0)
            let segments = wallet.segments
            #expect(segments.map(\.source) == [
                .model(wallet.models[0]), .model(wallet.models[1]), .model(wallet.models[2]), .model(wallet.models[3]),
                .otherModels, .untracked,
            ])
            #expect(segments.map(\.value) == [600, 500, 400, 300, 300, 0])
            let fractions: [Double] = [0.2, 500.0 / 3_000, 400.0 / 3_000, 0.1, 0.1, 0]
            #expect(Wallet.segmentFractions(of: wallet) == fractions)
            #expect(WalletUsageBar.legendEntries(of: wallet).map(\.label).last == L("Other models"))
            #expect(WalletUsageBar.legendEntries(of: wallet).count == 5)
        }

        @Test func otherSumsDollarWalletsBySellMicros() {
            let models = (0..<5).map { index in
                Balance.WalletModel(id: "p/m\(index)", name: "M\(index)", providerName: "P", tokens: 1, sellMicros: 1_000 * (5 - index))
            }
            let wallet = Wallet(kind: .paid, unit: .microUSD, limit: 100_000, used: 15_000, level: .ok, expiresAt: nil, models: models, untracked: 0)
            #expect(wallet.segments.map(\.value) == [5_000, 4_000, 3_000, 2_000, 1_000, 0])
            #expect(wallet.segments[4].source == .otherModels)
        }

        @Test func fourOrFewerModelsAreNotGrouped() {
            let wallet = Self.wallet(used: 1_000, limit: 1_000, models: [400, 300, 200, 50], untracked: 50)
            #expect(wallet.segments.map(\.source) == wallet.models.map { .model($0) } + [.untracked])
            #expect(wallet.segments.map(\.value) == [400, 300, 200, 50, 50])
            #expect(WalletUsageBar.legendEntries(of: wallet).map(\.label).last == L("Earlier usage"))
        }

        @Test func untrackedStaysGreyAfterOther() {
            let wallet = Self.wallet(used: 700, limit: 1_000, models: [100, 100, 100, 100, 100, 100], untracked: 100)
            let colors = wallet.segments.indices.map { WalletUsageBar.segmentColor(at: $0, of: wallet) }
            #expect(colors.last == .gray)
            #expect(!colors.dropLast().contains(.gray))
        }

        @Test func summariesSayTheAmountIsUsed() {
            let paid = Wallet(kind: .paid, unit: .microUSD, limit: 10_000_000, used: 2_500_000, level: .ok, expiresAt: nil, models: [], untracked: 0)
            #expect(WalletUsageBar.usageSummary(of: paid) == L("\("$2.50") of \("$10.00") used"))
            #expect(WalletUsageBar.title(of: paid) == L("Credit used"))
            let trial = Self.wallet(used: 500, limit: 1_000, models: [], untracked: 0)
            #expect(WalletUsageBar.usageSummary(of: trial)
                == L("\(500.formatted(.number))/\(1_000.formatted(.number)) tokens used"))
        }

        @Test func compactTokenSummaryAbbreviatesBothFigures() {
            let wallet = Self.wallet(used: 850_000, limit: 1_000_000, models: [], untracked: 0)
            let used = 850_000.formatted(.number.notation(.compactName))
            let limit = 1_000_000.formatted(.number.notation(.compactName))
            #expect(used.contains("850"))
            #expect(!limit.contains("000"))
            #expect(WalletUsageBar.usageSummary(of: wallet, compact: true) == L("\(used)/\(limit) used"))
            // The sheet keeps full figures.
            #expect(WalletUsageBar.usageSummary(of: wallet)
                == L("\(850_000.formatted(.number))/\(1_000_000.formatted(.number)) tokens used"))
        }

        @Test func compactTokenSummaryStaysShortWhenOverflowed() {
            let wallet = Self.wallet(used: 1_000_200, limit: 1_000_000, models: [], untracked: 0)
            let summary = WalletUsageBar.usageSummary(of: wallet, compact: true)
            #expect(!summary.contains("000"))
            #expect(summary.count < 20)
        }

        @Test func compactDollarSummaryIsUnchanged() {
            let paid = Wallet(kind: .paid, unit: .microUSD, limit: 10_000_000, used: 2_500_000, level: .ok, expiresAt: nil, models: [], untracked: 0)
            #expect(WalletUsageBar.usageSummary(of: paid, compact: true) == WalletUsageBar.usageSummary(of: paid))
        }

        @Test func theTooltipCarriesTheExpiryTheFooterOmits() {
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let expiresAt = now.addingTimeInterval(86_400 * 30)
            let wallet = Self.expiring(expiresAt, level: .ok)
            #expect(WalletUsageBar.tooltip(of: wallet, now: now).contains(WalletUsageBar.expiryText(expiresAt, now: now)))
        }

        @Test func modelPaletteHasNoLevelLikeColours() {
            let palette = WalletUsageBar.modelPalette
            #expect(palette.count >= 6)
            #expect(Set(palette.map(\.description)).count == palette.count)
            for levelLike: Color in [.green, .yellow, .orange, .red, .pink, .mint, .gray] {
                #expect(!palette.contains(levelLike))
            }
        }

        @Test func decodesBalanceWithoutWallets() throws {
            let balance = try #require(Balance.parse(try Self.object(Self.legacyJSON)))
            #expect(balance.wallets.isEmpty)
            #expect(balance.plan == "topup")
            #expect(balance.tokenQuota == .init(used: 50_000, limit: 50_000))
            #expect(balance.balanceMicros == 7_500_000)
            #expect(balance.totalTokensUsed == 180_000)
            #expect(balance.lowBalance)
            #expect(balance.totalBudgetUsedPercent == 25.0)
            #expect(!balance.quotaFallbackActive)
            #expect(balance.models.map(\.id) == ["openai/gpt-4o"])
            #expect(balance.models.first?.tokensRemaining == 300_000)
        }

        @Test func decodesWalletsAlongsideTheExistingFields() throws {
            var object = try Self.object(Self.legacyJSON)
            object["wallets"] = try Self.object(Self.walletsJSON)["wallets"]
            let balance = try #require(Balance.parse(object))
            #expect(balance.wallets.map(\.kind) == [.trial, .paid])
            #expect(balance.balanceMicros == 7_500_000)
        }
    }
}

extension AIPanelControllerBalanceTests {
    /// The AI panel footer is one line naming the balance that gates the next
    /// turn; the full wallets sit behind it in a popover.
    @MainActor
    @Suite("AI panel footer line")
    struct FooterLine {
        private typealias Balance = AIPanelController.Balance
        private typealias Wallet = AIPanelController.Balance.Wallet

        private static let now = Date(timeIntervalSince1970: 1_800_000_000)

        private static func trial(
            used: Int, limit: Int = 1_000_000, level: Wallet.Level = .ok, expiresAt: Date? = now.addingTimeInterval(86_400 * 10)
        ) -> Wallet {
            Wallet(kind: .trial, unit: .tokens, limit: limit, used: used, level: level, expiresAt: expiresAt, models: [], untracked: 0)
        }

        private static func paid(used: Int = 2_500_000, limit: Int = 10_000_000, level: Wallet.Level = .ok) -> Wallet {
            Wallet(kind: .paid, unit: .microUSD, limit: limit, used: used, level: level, expiresAt: nil, models: [], untracked: 0)
        }

        private static func balance(
            plan: String = "topup", wallets: [Wallet], balanceMicros: Int = 7_500_000,
            used: Int = 0, limit: Int = 0, lowBalance: Bool = false, quotaFallbackActive: Bool = false
        ) -> Balance {
            var balance = Balance(
                plan: plan, tokenQuota: .init(used: used, limit: limit), balanceMicros: balanceMicros,
                totalTokensUsed: nil, lowBalance: lowBalance, totalBudgetUsedPercent: nil, models: [],
                quotaFallbackActive: quotaFallbackActive
            )
            balance.wallets = wallets
            return balance
        }

        @Test func anActiveTrialGatesEvenWithAPaidWallet() {
            let trial = Self.trial(used: 400_000)
            #expect(Self.balance(wallets: [trial, Self.paid()]).primaryWallet(now: Self.now) == trial)
        }

        @Test func aPaidWalletTakesOverOnceTheTrialIsSpentOrExpired() {
            let paid = Self.paid()
            let spentByLevel = Self.trial(used: 900_000, level: .exhausted)
            let spentByFigures = Self.trial(used: 1_000_000)
            let expired = Self.trial(used: 10, expiresAt: Self.now.addingTimeInterval(-60))
            for trial in [spentByLevel, spentByFigures, expired] {
                #expect(Self.balance(wallets: [trial, paid]).primaryWallet(now: Self.now) == paid)
            }
        }

        @Test func aSpentTrialStaysPrimaryWithoutAPaidWallet() {
            let trial = Self.trial(used: 4_400, limit: 1_000, level: .exhausted)
            #expect(Self.balance(wallets: [trial]).primaryWallet(now: Self.now) == trial)
            #expect(Self.balance(wallets: []).primaryWallet(now: Self.now) == nil)
        }

        @Test func anActiveTrialShowsTokensLeftAndItsExpiry() {
            let trial = Self.trial(used: 400_000)
            let line = BalanceFooterLine(balance: Self.balance(wallets: [trial, Self.paid()]), now: Self.now)
            let left = 600_000.formatted(.number.notation(.compactName))
            #expect(line.text == [
                L("Free trial"), L("\(left) tokens left"), WalletUsageBar.expiryText(trial.expiresAt!, now: Self.now),
            ].joined(separator: " · "))
            #expect(line.indicator == .green)
        }

        /// Reported from use: an overdrawn trial read "4,4K/1K used". The
        /// server admits a turn while the trial has headroom and charges it
        /// afterwards, so `used` can pass `limit`.
        @Test func anOverdrawnTrialReadsUsedUpAndKeepsTheTrueFigureInTheTooltip() {
            let trial = Self.trial(used: 4_400, limit: 1_000, level: .exhausted)
            let line = BalanceFooterLine(balance: Self.balance(plan: "trial", wallets: [trial]), now: Self.now)
            #expect(line.text == [L("Free trial"), L("Used up")].joined(separator: " · "))
            #expect(!line.text.contains("/"))
            #expect(line.tooltip?.contains(WalletUsageBar.usageSummary(of: trial)) == true)
            #expect(line.indicator == .red)
        }

        @Test func anExpiredTrialWithoutAPaidWalletSaysSo() {
            let expiresAt = Self.now.addingTimeInterval(-60)
            let trial = Self.trial(used: 10, expiresAt: expiresAt)
            let line = BalanceFooterLine(balance: Self.balance(plan: "trial", wallets: [trial]), now: Self.now)
            #expect(line.text == [L("Free trial"), WalletUsageBar.expiryText(expiresAt, now: Self.now)].joined(separator: " · "))
            #expect(line.indicator == .gray)
        }

        @Test func aPaidAccountShowsItsCredit() {
            let paid = Self.paid(level: .warning)
            let line = BalanceFooterLine(
                balance: Self.balance(wallets: [Self.trial(used: 1_000_000), paid], lowBalance: true), now: Self.now
            )
            #expect(line.text == L("$\("7.50") credit"))
            #expect(line.showsLowBalance)
            #expect(line.indicator == .yellow)
            #expect(line.tooltip == WalletUsageBar.tooltip(of: paid, now: Self.now))
            // The warning must not hide the figures it is about.
            #expect(line.help == L("Your balance is running low — add more credit soon.") + "\n" + line.tooltip!)
        }

        @Test func theHelpIsTheTooltipWhenTheBalanceIsNotLow() {
            let line = BalanceFooterLine(balance: Self.balance(wallets: [Self.paid()]), now: Self.now)
            #expect(!line.showsLowBalance)
            #expect(line.help == line.tooltip)
        }

        /// A trial granted as money, not tokens, must not read its
        /// micro-dollars as a token count.
        @Test func aTrialMeteredInMoneyShowsMoneyLeft() {
            let trial = Wallet(
                kind: .trial, unit: .microUSD, limit: 5_000_000, used: 1_250_000, level: .ok,
                expiresAt: Self.now.addingTimeInterval(86_400), models: [], untracked: 0
            )
            let line = BalanceFooterLine(balance: Self.balance(plan: "trial", wallets: [trial]), now: Self.now)
            #expect(line.text == [
                L("Free trial"), L("\("$3.75") left"), WalletUsageBar.expiryText(trial.expiresAt!, now: Self.now),
            ].joined(separator: " · "))
            #expect(!line.text.contains(L("\(3_750_000.formatted(.number.notation(.compactName))) tokens left")))
        }

        /// A server that predates `wallets` still sends `plan`,
        /// `tokenQuota` and the balance.
        @Test func aLegacyTopupAccountShowsCreditByIsExhausted() {
            let healthy = BalanceFooterLine(balance: Self.balance(wallets: []), now: Self.now)
            #expect(healthy.text == L("$\("7.50") credit"))
            #expect(healthy.indicator == .green)
            let empty = BalanceFooterLine(balance: Self.balance(wallets: [], balanceMicros: 0), now: Self.now)
            #expect(empty.indicator == .red)
        }

        @Test func aLegacyTrialShowsTokensLeftOrUsedUp() {
            let left = BalanceFooterLine(
                balance: Self.balance(plan: "trial", wallets: [], balanceMicros: 0, used: 20_000, limit: 50_000, quotaFallbackActive: true),
                now: Self.now
            )
            #expect(left.text == [L("Free trial"), L("\(30_000.formatted(.number.notation(.compactName))) tokens left")]
                .joined(separator: " · "))
            #expect(left.indicator == .green)
            let spent = BalanceFooterLine(
                balance: Self.balance(plan: "trial", wallets: [], balanceMicros: 0, used: 60_000, limit: 50_000, quotaFallbackActive: true),
                now: Self.now
            )
            #expect(spent.text == [L("Free trial"), L("Used up")].joined(separator: " · "))
            #expect(spent.indicator == .red)
        }

        /// A zero limit is an unmetered grant, not a spent one.
        @Test func aZeroLimitIsNotUsedUp() {
            let line = BalanceFooterLine(
                balance: Self.balance(plan: "trial", wallets: [], balanceMicros: 0, used: 10, limit: 0, quotaFallbackActive: true),
                now: Self.now
            )
            #expect(line.text == L("Free trial"))
            #expect(!Self.trial(used: 10, limit: 0).isSpent)
        }

        @Test func anOverrideWithZeroBalanceIsNotRed() {
            let line = BalanceFooterLine(
                balance: Self.balance(plan: "pro", wallets: [], balanceMicros: 0, used: 67_430, limit: 1_000_000, quotaFallbackActive: true),
                now: Self.now
            )
            #expect(line.indicator == .green)
        }

        @Test func noBalanceYetReadsLoading() {
            let line = BalanceFooterLine(balance: nil, now: Self.now)
            #expect(line.text == L("Loading usage…"))
            #expect(line.tooltip == nil)
        }

        @Test func thePopoverAlwaysIncludesTheWalletTheLineNames() {
            let expired = Self.trial(used: 10, expiresAt: Self.now.addingTimeInterval(-60))
            let alone = Self.balance(plan: "trial", wallets: [expired])
            #expect(BalanceFooterLine.detailWallets(of: alone, now: Self.now) == [expired])
            // Beside a paid wallet the expired trial stays off the popover.
            let paid = Self.paid()
            #expect(BalanceFooterLine.detailWallets(of: Self.balance(wallets: [expired, paid]), now: Self.now) == [paid])
            let live = Self.trial(used: 10)
            #expect(BalanceFooterLine.detailWallets(of: Self.balance(wallets: [live, paid]), now: Self.now) == [live, paid])
        }

        /// A spent trial that has not expired yet no longer gates anything
        /// beside a paid wallet, so it stays off the popover like an expired
        /// one, unless it is the wallet the line names.
        @Test func aSpentTrialIsListedOnlyWhenTheLineNamesIt() {
            let paid = Self.paid()
            for spent in [Self.trial(used: 1_000_000), Self.trial(used: 10, level: .exhausted)] {
                #expect(BalanceFooterLine.detailWallets(of: Self.balance(wallets: [spent, paid]), now: Self.now) == [paid])
                #expect(BalanceFooterLine.detailWallets(of: Self.balance(plan: "trial", wallets: [spent]), now: Self.now) == [spent])
            }
        }

        @Test func aLegacyBalanceWithoutModelsHasNoDetails() {
            #expect(!BalanceFooterLine.hasDetails(Self.balance(wallets: []), now: Self.now))
            #expect(BalanceFooterLine.hasDetails(Self.balance(wallets: [Self.paid()]), now: Self.now))
        }

        /// The popover opts in; the License sheet keeps its figures unchanged.
        @Test func theCappedHeaderReadsUsedUpOnlyWhenOverdrawn() {
            let over = Self.trial(used: 4_400, limit: 1_000, level: .exhausted)
            #expect(WalletUsageBar.headerSummary(of: over, compact: false, capsOverflow: true) == L("Used up"))
            #expect(WalletUsageBar.headerSummary(of: over, compact: false, capsOverflow: false) == WalletUsageBar.usageSummary(of: over))
            let under = Self.trial(used: 400, limit: 1_000)
            #expect(WalletUsageBar.headerSummary(of: under, compact: false, capsOverflow: true) == WalletUsageBar.usageSummary(of: under))
        }
    }
}
