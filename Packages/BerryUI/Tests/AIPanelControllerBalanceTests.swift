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
