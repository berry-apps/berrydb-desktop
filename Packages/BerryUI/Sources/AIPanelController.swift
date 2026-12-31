import BerryAI
import BerryAppGroup
import BerryCore
import BerryDataSourceKit
import BerryDriverKit
import BerryGraph
import BerryLicense
import BerryStore
import CryptoKit
import Foundation
import Observation

/// Drives the AI panel: owns the per-connection
/// `AISession`, the local tool executor, the inline approval flow, and the
/// switches. Rebuilt whenever the workspace's active session
/// changes. The heavy lifting (SSE, tools) lives in BerryAI; this is the glue
/// to the workspace + license + editor.
@MainActor
@Observable
public final class AIPanelController {
    /// Why the chat is or isn't usable right now — drives the panel's gate.
    public enum Availability: Equatable, Sendable {
        case noConnection
        case unlicensed
 /// switched off for this connection (default on production).
        case disabledForConnection
 /// First use of this connection must accept the metadata policy.
        case needsConsent
        case ready
    }

     /// A statement the agent wants to run, awaiting the user's decision.
    public struct PendingApproval: Identifiable, Equatable {
        public let id: UUID
        public let sql: String
        public let danger: DangerLevel
        public let createdAt: Date
        public let timeoutSeconds: TimeInterval
        /// Rated safe and proven read-only throughout by the executor.
        public let readOnly: Bool
        /// Set when the statement would have run without a card but the
        /// read-only connection could not take it.
        public let notAutoRunReason: ReadOnlyUnavailableReason?
        /// The assistant asked for the statement's plan, and approving the
        /// card does not run the statement.
        public let planOnly: Bool
        /// How many statements the text has.
        public let statementCount: Int
        /// What they do, as far as it is known.
        public let operations: [ClassifiedOperation]
        /// What a connection that asks before every write would say. Most
        /// writes are `.safe` to `danger` off production, and the card is
        /// the only place where a person sees them before they run.
        private let writeLevel: DangerLevel
        /// The level the card warns about: `danger`, or that the statement
        /// writes where `danger` has nothing to say. None when it is not run.
        public var warnedLevel: DangerLevel {
            if planOnly { return .safe }
            return danger == .safe ? writeLevel : danger
        }
        /// Whether the card looks like one for a DROP: something in it cannot
        /// be brought back or has no WHERE, or the write gate asks for more
        /// than that the statement writes, as on production. An ordinary
        /// INSERT or UPDATE has the line that it writes and no more.
        public var isDangerous: Bool {
            if planOnly { return false }
            if operations.contains(where: { $0.effect.isFinal }) { return true }
            switch danger {
            case .safe, .confirm(.write), .confirm(.batch): return false
            default: return true
            }
        }
        /// The name the card asks to be typed before Run, when the write
        /// gate confirms the statement only with one. The gate compares
        /// what was typed; the card only collects it.
        public var expectedTypedName: String? {
            if case .typedConfirm(let name, _) = danger { return name }
            return nil
        }
        public var offersRunAllSafe: Bool { RunAllSafeTrust.offersButton(danger: danger, readOnly: readOnly) }
        public var isExpired: Bool {
            Date().timeIntervalSince(createdAt) >= timeoutSeconds
        }

        public init(
            id: UUID = UUID(),
            sql: String,
            danger: DangerLevel,
            createdAt: Date = Date(),
            timeoutSeconds: TimeInterval = 110,
            readOnly: Bool = false,
            notAutoRunReason: ReadOnlyUnavailableReason? = nil,
            planOnly: Bool = false,
            statementCount: Int = 1,
            operations: [ClassifiedOperation] = []
        ) {
            self.id = id
            self.sql = sql
            self.danger = danger
            self.createdAt = createdAt
            self.timeoutSeconds = timeoutSeconds
            self.readOnly = readOnly
            self.notAutoRunReason = notAutoRunReason
            self.planOnly = planOnly
            self.statementCount = statementCount
            self.operations = operations
            // What the card names is the worst of them.
            let sharpest = operations.filter { $0.effect.isFinal }
            writeLevel = ProtectionGate.level(
                for: [sharpest.isEmpty ? operations : sharpest],
                policy: ProtectionPolicy(ConnectionProtection(confirmation: .everyWrite), softDeletionConfirms: true),
                target: WriteTarget(sessionID: id, connectionName: "", databaseName: nil, driver: nil)
            )
        }

        /// What stands above the text beside the number of its lines. A
        /// single read has nothing.
        var details: [String] {
            var details = statementCount > 1 ? [L("\(statementCount) statements")] : []
            if !planOnly, let effects = AlertWritePrompter.effectSummary(operations) { details.append(effects) }
            return details
        }

        /// What the card asks for, in the localization `bundle` holds.
        func title(in bundle: Bundle = berryModuleBundle) -> String {
            planOnly
                ? String(localized: "The assistant wants the query plan of this SQL", bundle: bundle)
                : String(localized: "The assistant wants to run this SQL", bundle: bundle)
        }

        /// The line of a card that runs nothing, in the localization
        /// `bundle` holds.
        func planOnlyMessage(in bundle: Bundle = berryModuleBundle) -> String? {
            planOnly ? String(localized: "Only gets the plan. The statement is not run.", bundle: bundle) : nil
        }

        /// The line the card shows for `notAutoRunReason`.
        public var notAutoRunMessage: String? { notAutoRunMessage(in: berryModuleBundle) }

        /// The line in the localization `bundle` holds, so a test can read
        /// the Vietnamese line in a process that runs in English.
        func notAutoRunMessage(in bundle: Bundle) -> String? {
            switch notAutoRunReason {
            case nil:
                return nil
            case .sessionState:
                return String(
                    localized: "Not run automatically: this session has state a read-only connection can't see, such as a temporary table, a USE or search_path change, or an open transaction.",
                    bundle: bundle
                )
            case .connectionFailed(let detail):
                let shown = Self.ownDetail(detail, in: bundle) ?? detail
                return String(localized: "Not run automatically: BerryDB couldn't open a read-only connection (\(shown)).", bundle: bundle)
            }
        }

        /// The reasons BerryDB gives itself, rather than a driver or a
        /// server, in the card's language. A driver's or a server's words
        /// are shown as they came, like every other database error the app
        /// shows.
        private static func ownDetail(_ detail: String, in bundle: Bundle) -> String? {
            switch detail {
            case ReadOnlyUnavailableReason.notSetUpDetail:
                return String(localized: "no read-only connection is set up for this session", bundle: bundle)
            case ReadOnlyUnavailableReason.sessionClosedDetail:
                return String(localized: "the session is closed", bundle: bundle)
            case ReadOnlyUnavailableReason.cancelledDetail:
                return String(localized: "cancelled", bundle: bundle)
            case ReadOnlyUnavailableReason.openTimedOutDetail:
                return String(localized: "no answer within 15 seconds", bundle: bundle)
            default:
                return nil
            }
        }
    }

 /// An MCP tool call awaiting the user's decision.
    public struct PendingMCPApproval: Identifiable, Equatable {
        public let id = UUID()
        public let serverID: String
        public let toolName: String
        public let argumentsJSON: String
    }

 /// AI usage/access state from `GET /v1/ai/balance`. Unconditional
    /// now: every account gets both its trial-era `tokenQuota` snapshot (frozen
    /// once a trial converts to a balance — see the server's doc comment on
    /// `BalanceResponse`) *and* its pay-as-you-go `balanceMicros`/`models`, so
    /// the UI can show all three usage bars (trial, and each selectable
    /// model) together rather than branching on current plan.
    public struct Balance: Equatable, Sendable {
        public struct TokenQuota: Equatable, Sendable {
            public let used: Int
            public let limit: Int
 /// `limit == 0` means unlimited — never report that as exhausted.
            public var isExhausted: Bool { limit > 0 && used >= limit }
        }
        public struct Model: Equatable, Identifiable, Sendable {
            public let id: String
            public let name: String
            /// The provider serving this model. Two providers can offer
            /// models with the same `name`, so `name` alone does not say
            /// which one serves a request.
            public let providerID: String
            /// The provider's display name, or `providerID` when the backend
            /// sends no usable name.
            public let providerName: String
            public let tokensRemaining: Int
            /// Tokens this model's lifetime topped-up credit would have
            /// bought — the "total" a usage bar fills against. 0 for an
            /// account that has never topped up.
            public let tokensTotal: Int
            /// `tokensTotal - tokensRemaining` — an approximation of tokens
            /// spent on this model so far (spend isn't tracked per model
            /// server-side; see the server's `ModelBalance` doc comment).
            public let tokensUsed: Int

            /// Reads one `models[]` entry of `GET /v1/ai/balance`, or nil when
            /// a required key is missing so a malformed entry drops out of the
            /// list instead of failing the whole balance.
            static func parse(_ entry: [String: Any]) -> Model? {
                guard let id = entry["id"] as? String, let name = entry["name"] as? String,
                      let tokensRemaining = entry["tokens_remaining"] as? Int,
                      let tokensTotal = entry["tokens_total"] as? Int,
                      let tokensUsed = entry["tokens_used"] as? Int
                else { return nil }
                // Backends that predate `provider_id` and `provider_name` omit
                // them. Their ids have the same "{provider}/{model}" shape, and
                // the model part can itself contain "/", as in
                // "openrouter/openai/gpt-4o-mini", so only the first segment
                // names the provider.
                let sentProviderID = entry["provider_id"] as? String ?? ""
                let providerID = sentProviderID.isEmpty ? String(id.prefix { $0 != "/" }) : sentProviderID
                let sentProviderName = (entry["provider_name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let providerName = sentProviderName.isEmpty ? providerID : sentProviderName
                return Model(
                    id: id, name: name, providerID: providerID, providerName: providerName,
                    tokensRemaining: tokensRemaining, tokensTotal: tokensTotal, tokensUsed: tokensUsed
                )
            }

            /// `name`, plus the provider only when another model in `models`
            /// has the same name. The collapsed picker and the footer estimate
            /// are single lines: they need the provider to tell such models
            /// apart, but naming it for every model would crowd out the rest
            /// of the line.
            static func label(for model: Model, in models: [Model]) -> String {
                let nameIsShared = models.contains { $0.id != model.id && $0.name == model.name }
                return nameIsShared ? "\(model.name) (\(model.providerName))" : model.name
            }
        }
        public let plan: String
        public let tokenQuota: TokenQuota
        public internal(set) var balanceMicros: Int
        /// Cumulative tokens spent so far across every model this account has
        /// used — informational context next to `models`' forward-looking
        /// `tokensRemaining`, which is what actually predicts "when" the
        /// balance runs out. `nil` for an account that hasn't sent an AI turn yet.
        public let totalTokensUsed: Int?
        /// True once the balance drops below the admin-configured minimum
        /// top-up — only for an account that has topped up at least once.
        public let lowBalance: Bool
        /// Combined % of lifetime top-up credit spent so far — unlike each
        /// `Model` bar above (priced at *that* model's own selling rate),
        /// this is accurate regardless of which models were mixed to get
        /// there, since every model draws down this same shared balance.
        /// `nil` for an account that has never topped up.
        public let totalBudgetUsedPercent: Double?
        public let models: [Model]
        /// Server's own `budget_override.is_some() || plan == "trial"` —
        /// whether `tokenQuota` can currently keep this account usable even
        /// at `balanceMicros <= 0` (`check_ai_allowance`, main.rs). Bug found
        /// 2026-08-11 (real account data: a "pro" plan key with an admin
        /// `token_budget` override, `balanceMicros` permanently 0 since it
        /// never did a real top-up): `isExhausted` used to key off
        /// `plan == "trial"` alone, so this exact non-trial-but-overridden
        /// shape read as exhausted forever regardless of how much token
        /// budget was left — chat kept working (the server correctly used
        /// the override), the banner just never noticed. Reading the
        /// server's own gate condition instead of re-deriving (and
        /// diverging from) it fixes every shape, not just this one.
        public let quotaFallbackActive: Bool
        /// The account's trial and paid wallets, each with its usage split
        /// by model. Empty when the server predates the `wallets` field, so
        /// the views fall back to `tokenQuota` and `models`.
        public var wallets: [Wallet] = []
        /// False while this device has not confirmed the account's email
        /// with a mailed code; the server then reports no paid balance for
        /// it. A server that predates the field sends none, which reads as
        /// confirmed.
        public var verified = true

        /// One `models[]` entry of a wallet. Its share of the wallet is
        /// `tokens` in a token wallet and `sellMicros` in a dollar wallet.
        public struct WalletModel: Equatable, Identifiable, Sendable {
            public let id: String
            public let name: String
            public let providerName: String
            public let tokens: Int
            public let sellMicros: Int

            static func parse(_ entry: [String: Any]) -> WalletModel? {
                guard let id = entry["id"] as? String, let name = entry["name"] as? String,
                      let tokens = entry["tokens"] as? Int, let sellMicros = entry["sell_micros"] as? Int
                else { return nil }
                let sentProviderName = (entry["provider_name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return WalletModel(
                    id: id, name: name,
                    providerName: sentProviderName.isEmpty ? String(id.prefix { $0 != "/" }) : sentProviderName,
                    tokens: tokens, sellMicros: sellMicros
                )
            }
        }

        /// One entry of `wallets`. `level` is the server's own verdict and is
        /// shown as sent rather than recomputed from `used` and `limit`, so
        /// the colour always agrees with what the server enforces. The one
        /// exception is an expired trial: it reads `exhausted` with headroom
        /// left, and an account that has since paid keeps receiving it, so
        /// the views draw it as history (`isExpired`) instead of as a block.
        public struct Wallet: Equatable, Identifiable, Sendable {
            public enum Kind: String, Sendable { case trial, paid }
            public enum Unit: String, Sendable {
                case tokens
                /// Millionths of a US dollar.
                case microUSD = "micro_usd"
            }
            public enum Level: String, Sendable { case ok, warning, exhausted }

            public let kind: Kind
            public let unit: Unit
            public let limit: Int
            /// Can exceed `limit`.
            public internal(set) var used: Int
            public let level: Level
            /// `nil` for a wallet that never expires.
            public let expiresAt: Date?
            /// Sorted by value, largest first, by the server.
            public let models: [WalletModel]
            /// Usage recorded before the server tracked it per model.
            public let untracked: Int

            public var id: Kind { kind }

            public func value(of model: WalletModel) -> Int {
                unit == .tokens ? model.tokens : model.sellMicros
            }

            /// True once `expiresAt` has passed. A wallet without an expiry
            /// never expires.
            public func isExpired(now: Date = Date()) -> Bool {
                Self.isExpired(expiresAt, now: now)
            }

            static func isExpired(_ expiresAt: Date?, now: Date) -> Bool {
                expiresAt.map { $0 <= now } ?? false
            }

            /// The wallets the AI panel's usage popover shows. An expired
            /// trial no longer gates anything the account can do, and its
            /// red bar above a healthy credit row reads as AI being blocked,
            /// so only the License sheet keeps it.
            public static func footerWallets(_ wallets: [Wallet], now: Date = Date()) -> [Wallet] {
                wallets.filter { !$0.isExpired(now: now) }
            }

            /// `used` has reached `limit`. The server charges a turn after
            /// admitting it, so `used` can pass `limit`; a zero limit is an
            /// unmetered grant.
            public var isOverdrawn: Bool {
                limit > 0 && used >= limit
            }

            /// Spent by the server's verdict or by the figures.
            public var isSpent: Bool {
                level == .exhausted || isOverdrawn
            }

            /// One drawn segment of the bar and its legend row.
            public struct Segment: Equatable, Sendable {
                public enum Source: Equatable, Sendable {
                    case model(WalletModel)
                    /// Every model past the first `shownModelCount`, summed.
                    case otherModels
                    case untracked
                }

                public let source: Source
                public let value: Int
            }

            /// The legend lists every model ever used on the wallet, and the
            /// License sheet has a fixed height with scrolling off, so models
            /// past this many share one segment.
            public static let shownModelCount = 4

            /// The largest `shownModelCount` models (the server sorts them),
            /// one segment for the rest if any, then `untracked`, which is
            /// always last so it keeps its own colour.
            public var segments: [Segment] {
                var segments = models.prefix(Self.shownModelCount).map { Segment(source: .model($0), value: value(of: $0)) }
                let rest = models.dropFirst(Self.shownModelCount)
                if !rest.isEmpty {
                    segments.append(Segment(source: .otherModels, value: rest.reduce(0) { $0 + value(of: $1) }))
                }
                segments.append(Segment(source: .untracked, value: untracked))
                return segments
            }

            /// Each segment's share of the bar. The bar is
            /// `max(limit, used)` wide, so an overflowed wallet fills it
            /// exactly instead of drawing past its end. The segments' own sum
            /// widens it further only if it exceeds both, which keeps a
            /// response whose parts disagree with `used` inside the bar too.
            public static func segmentFractions(of wallet: Wallet) -> [Double] {
                let values = wallet.segments.map(\.value)
                let width = Double(max(wallet.limit, wallet.used, values.reduce(0) { $0 + max($1, 0) }))
                guard width > 0 else { return values.map { _ in 0 } }
                return values.map { Double(max($0, 0)) / width }
            }

            /// Unknown `kind`, `unit` or `level` values come from a newer
            /// server; such a wallet is dropped rather than drawn wrongly.
            static func parse(_ entry: [String: Any]) -> Wallet? {
                guard let kind = (entry["kind"] as? String).flatMap(Kind.init(rawValue:)),
                      let unit = (entry["unit"] as? String).flatMap(Unit.init(rawValue:)),
                      let level = (entry["level"] as? String).flatMap(Level.init(rawValue:)),
                      let limit = entry["limit"] as? Int, let used = entry["used"] as? Int
                else { return nil }
                return Wallet(
                    kind: kind, unit: unit, limit: limit, used: used, level: level,
                    expiresAt: (entry["expires_at"] as? Int).map { Date(timeIntervalSince1970: TimeInterval($0)) },
                    models: (entry["models"] as? [[String: Any]] ?? []).compactMap(WalletModel.parse),
                    untracked: entry["untracked"] as? Int ?? 0
                )
            }
        }

        /// Reads the `wallets` field; an absent or malformed field yields no
        /// wallets, never a failed balance. A kind repeated in one response
        /// keeps its first entry, since the views identify a wallet by kind.
        static func parseWallets(_ field: Any?) -> [Wallet] {
            var seen = Set<Wallet.Kind>()
            return (field as? [[String: Any]] ?? []).compactMap(Wallet.parse).filter { seen.insert($0.kind).inserted }
        }

        /// The wallet whose balance the next turn draws on, which the AI
        /// panel footer names. The trial gates while it is neither expired
        /// nor spent; after that the paid wallet does. A trial past either
        /// point is still returned when there is no paid wallet, so the
        /// footer can say why AI stopped.
        public func primaryWallet(now: Date = Date()) -> Wallet? {
            let trial = wallets.first { $0.kind == .trial }
            let paid = wallets.first { $0.kind == .paid }
            if let trial, !trial.isExpired(now: now), !trial.isSpent { return trial }
            return paid ?? trial
        }

        /// Mirrors `check_ai_allowance`'s actual gate: when a quota fallback
        /// (trial grant or admin override) is active, the account only reads
        /// as exhausted once *both* that quota and the balance are gone, not
 /// just one (#3) — otherwise it's balance-only.
        public var isExhausted: Bool {
            quotaFallbackActive ? (tokenQuota.isExhausted && balanceMicros <= 0) : balanceMicros <= 0
        }

        /// Takes the price of a finished turn off the balance, so the panel
        /// shows it before the server has booked it. Only for an account
        /// that pays from its credit alone: with a trial or an admin's token
        /// budget the answer does not say which of them paid, and a device
        /// that has not confirmed the account is shown no credit at all. The
        /// server's `level` stays as it was sent.
        mutating func charge(sellMicros: Int, now: Date = Date()) {
            guard verified, !quotaFallbackActive, balanceMicros > 0 else { return }
            guard primaryWallet(now: now)?.kind != .trial else { return }
            balanceMicros = max(0, balanceMicros - sellMicros)
            for index in wallets.indices where wallets[index].kind == .paid && wallets[index].unit == .microUSD {
                wallets[index].used += sellMicros
            }
        }

        /// The models one provider serves, which the model picker shows as
        /// one section. `id` is the provider id.
        struct ProviderGroup: Identifiable {
            let id: String
            let name: String
            var models: [Model]
        }

        /// Groups `models` by provider without reordering them: a provider's
        /// group sits where its first model was, because the server's order
        /// is the order the picker has always shown.
        static func groupedByProvider(_ models: [Model]) -> [ProviderGroup] {
            var groups: [ProviderGroup] = []
            var groupIndexByProvider: [String: Int] = [:]
            for model in models {
                if let index = groupIndexByProvider[model.providerID] {
                    groups[index].models.append(model)
                } else {
                    groupIndexByProvider[model.providerID] = groups.count
                    groups.append(ProviderGroup(id: model.providerID, name: model.providerName, models: [model]))
                }
            }
            return groups
        }

        /// Fetches `GET /v1/ai/balance`. Shared by the AI panel footer and
        /// `LicenseView`'s per-model breakdown so both read the identical
        /// shape rather than duplicating the parsing.
        ///
        /// This poll is often the first call to meet a 401 for an account
        /// scheduled for deletion, and the first to succeed again once the
        /// deletion is cancelled elsewhere, so `onAccountState` gets the
        /// pending answer, or nil on success.
        public static func fetch(
            token: String, backendURL: URL,
            onAccountState: (@Sendable (PendingDeletion?) async -> Void)? = nil
        ) async -> Balance? {
            var request = URLRequest(url: backendURL.appendingPathComponent("v1/ai/balance"))
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            guard let (data, response) = try? await ServiceSession().data(for: request),
                  let http = response as? HTTPURLResponse
            else { return nil }
            guard http.statusCode == 200,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                if http.statusCode == 401, let onAccountState,
                   let apiError = try? JSONDecoder().decode(APIError.self, from: data),
                   apiError.isAccountPendingDeletion {
                    await onAccountState(PendingDeletion(purgeAt: apiError.purgeDate))
                }
                return nil
            }
            await onAccountState?(nil)
            return parse(object)
        }

        /// Reads a decoded `GET /v1/ai/balance` body, or nil when a field
        /// every server version sends is missing.
        static func parse(_ object: [String: Any]) -> Balance? {
            guard let plan = object["plan"] as? String,
                  let quotaObject = object["token_quota"] as? [String: Any],
                  let quotaUsed = quotaObject["used"] as? Int,
                  let quotaLimit = quotaObject["limit"] as? Int,
                  let balanceMicros = object["balance_micros"] as? Int
            else { return nil }

            let tokenQuota = TokenQuota(used: quotaUsed, limit: quotaLimit)
            let models = (object["models"] as? [[String: Any]] ?? []).compactMap(Model.parse)
            return Balance(
                plan: plan, tokenQuota: tokenQuota, balanceMicros: balanceMicros,
                totalTokensUsed: object["total_tokens_used"] as? Int,
                lowBalance: object["low_balance"] as? Bool ?? false,
                totalBudgetUsedPercent: object["total_budget_used_percent"] as? Double,
                models: models,
                // Default mirrors the old (buggy) `plan == "trial"` heuristic
                // this replaces — only reachable talking to a backend that
                // predates this field.
                quotaFallbackActive: object["quota_fallback_active"] as? Bool ?? (plan == "trial"),
                wallets: parseWallets(object["wallets"]),
                verified: object["verified"] as? Bool ?? true
            )
        }
    }

    private let license: LicenseManager
    /// Nil in a copy built without the service's address (`BerryService`).
    private let backendURL: URL?

    /// propose_sql bridge — the workspace inserts the SQL into an editor tab.
    /// Second value is an optional tab title, used only when a tab has to be
    /// created — that tab was always landing as "Untitled"
 ///
    public var onPropose: ((String, String?) -> Void)?
    /// The same statement while it is still being written.
    var onProposalPart: ((String) -> Void)?

 /// SQL-tab tool bridges. The
    /// workspace supplies these reading the active `EditorDocument`; when nil the
    /// tools report no active tab. `activeTabStatements` takes the tool's raw
    /// "all"/"selection"/"cursor" so this controller never names `EditorDocument`.
    public var readActiveTab: (() -> ActiveTabSnapshot?)?
    /// What any open tab shows, for `read_current_tab`.
    @ObservationIgnored var readTab: ((TabRequest, TabAccess) -> TabAnswer?)?
    /// All open panes, numbered, so the AI can disambiguate a split (get_open_tabs).
    public var readOpenTabs: (() -> OpenTabsSnapshot?)?
    public var activeTabStatements: ((String) throws -> [String])?
    /// Where a statement the assistant runs without a card goes. Set by the
    /// workspace, which owns the read-only connections.
    public var readOnlyRoute: (@MainActor (Session) async -> ReadOnlyRoute)?
    /// Makes the assistant's query plans. Set by the workspace, which owns
    /// the connections they are made on.
    public var planRouter: PlanRouter?
    /// Live tab/pane/action-log snapshot for `get_ui_state`/`query_ui_graph`
 /// unlike `readOpenTabs`, carries every tab in
    /// each pane, not just the active one.
    public var uiGraphSnapshot: (() -> UIGraphSnapshot?)?
    /// The command palette / menu bar's action registry, re-described for AI
 /// routing — see `UIActionEntry`.
    public var uiActionEntries: (() -> [UIActionEntry])?
    /// AI Schema Review for a proposed new column (`preview_migration`,
 /// — `WorkspaceViewModel.previewNewColumn`.
    public var previewNewColumn: ((String, ColumnDesign) async -> [Insight]?)?
 /// Impact Simulator (`simulate_impact`)
    /// `WorkspaceViewModel.simulateImpact`, same as Graph Explorer uses.
    public var simulateImpact: ((String) async -> ImpactSimulator.Report?)?
 /// Daily Review digest (`get_daily_review`)
    /// `WorkspaceViewModel.maybeGenerateDailyReview`/`latestDailyReview`.
    public var maybeGenerateDailyReview: (() async -> DailyReviewAbsence?)?
    public var latestDailyReview: (() -> DailyReviewSummary?)?
 /// Slow-query ranking (`get_slow_queries`)
    /// `WorkspaceViewModel.slowestQueries`, base "ai" tier like History
    /// itself (not Intelligence-gated).
    public var slowestQueries: ((Int) -> [QueryHistoryEntry])?
    public var createDebugTab: ((String, String?) -> Void)?
 /// `open_mermaid_tab` (follow-up) — same action as `MermaidBlock`'s
    /// "Open in Tab" button (`openMermaidInTab` below), but reachable from a
    /// tool call instead of only a chat-bubble click.
    public var openMermaidTab: ((String, String?) -> Void)?
    public var onRefreshSchema: (() -> Void)?
    /// Forwards `AISession.onTurnAdmitted` (see its doc comment) — set once
    /// per `aiSession` construction in `bind()`, since `aiSession` itself is
    /// rebuilt on a genuine connection switch.
    public var onTurnAdmitted: (() -> Void)?
 /// read/write the artifact linked to a tab, so
    /// `QueryToolExecutor` can accumulate versions onto the same artifact
    /// across repeated tool calls instead of creating a new one each time —
    /// `WorkspaceViewModel.artifactID(forTab:)`/`setArtifactID(_:forTab:)`.
    public var resolveArtifactID: ((String) -> UUID?)?
    public var linkArtifact: ((String, UUID) -> Void)?
    /// Opens an artifact as it is now, for a mention and for the menu of a
    /// chip: `WorkspaceViewModel.openArtifact(id:)`.
    var openArtifact: ((UUID) -> OpenedResult)?
    /// Opens what belongs to an answer, by artifact and version:
    /// `WorkspaceViewModel.openArtifact(id:version:)`.
    var openResult: ((UUID, Int) -> OpenedResult)?
 /// opens the table/view a linkified `@{Name}` mention in a user's
    /// own bubble resolves to — `WorkspaceViewModel.selectObject(id:)`.
    public var openObject: ((String) -> Void)?
 /// Cmd-clicking a working-block action's payload opens it as
    /// a new editor tab — `WorkspaceViewModel.newEditorTab(text:)`. Unlike
    /// `openArtifact`, this text may never have been an artifact at all (a
    /// `get_schema` object list, a statement the model proposed but never ran).
    public var openTextInTab: ((String) -> Void)?
 /// opens a chat-rendered Mermaid diagram as its own tab, zoomable
    /// `WorkspaceViewModel.openMermaidDiagram(source:)`.
    public var openMermaidInTab: ((String) -> Void)?

    /// Bumped whenever a working block expands or collapses, or a mermaid
    /// diagram in the transcript reports a new rendered height, so the
    /// transcript can re-run its scroll-to-bottom.
    ///
    /// The disclosure's own `isExpanded` is `@State` private to
    /// `TurnWorkSummary`, and the diagram's height is private to
    /// `MermaidBlock`. Either changes the content height without changing any
    /// text — so nothing the panel already observes moves, and it kept the old
    /// scroll offset with the newest content off screen. A counter rather than
    /// a Bool: two changes in a row must each register.
    public private(set) var workingBlockLayoutGeneration = 0

    public func noteWorkingBlockLayoutChange() {
        workingBlockLayoutGeneration += 1
    }
 /// candidates for the `@` mention autocomplete
    /// `WorkspaceViewModel.matchingArtifactMentions(query:)`.
    public var mentionCandidates: ((String) -> [ArtifactMentionItem])?

    private var session: Session?
    public private(set) var dataSourceSession: DataSourceSession?
    public private(set) var aiSession: AISession?
    /// The session of the latest command palette query, while it runs.
    @ObservationIgnored private weak var paletteSession: AISession?
    private(set) var executor: QueryToolExecutor?

    /// Local chat history and sqlite-vec RAG, on a connection independent of
    /// `WorkspaceViewModel`'s own `BerryStore` (GRDB/SQLite is fine with multiple
    /// connections to the same store.sqlite). When it cannot be opened, as
    /// while another process holds its lock, the window's own store takes its
    /// place. Without that one either, which the window says, the chat goes on
    /// in memory and is not kept.
    private let store: BerryStore
    private let conversationSaves: ConversationSaves

 /// Saved conversations for the panel's history menu.
    public private(set) var threads: [AIThreadSummary] = []

    public private(set) var hasMoreThreads = true
    /// True while a `loadMoreThreads` page is in flight — guards the infinite
    /// scroll from firing overlapping loads as rows re-appear.
    public private(set) var isLoadingMore = false
    private let threadPageSize = 20

    /// Refresh the saved-conversation list from the backend for the current database/dialect.
    /// If `autoLoadLatest` is true and no conversation is currently active, loads the most recent thread.
    public func refreshThreads(autoLoadLatest: Bool = false) async {
        let fetched = await aiSession?.availableThreads(limit: threadPageSize) ?? []
        threads = fetched
        hasMoreThreads = fetched.count >= threadPageSize

        if autoLoadLatest, aiSession?.currentThreadID == nil, (aiSession?.transcript.isEmpty ?? true), let latest = threads.first {
            await openThread(latest.id)
        }
    }

    /// Load the next page of past conversations for the current database/dialect.
    /// Keyset cursor from the last row we hold — stable even if a thread is
 /// touched between page loads.
    public func loadMoreThreads() async {
        guard hasMoreThreads, !isLoadingMore, let cursor = threads.last else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        let fetched = await aiSession?.availableThreads(
            limit: threadPageSize,
            beforeUpdatedAt: Int(cursor.updatedAt),
            beforeID: cursor.id
        ) ?? []
        if fetched.isEmpty {
            hasMoreThreads = false
        } else {
            threads.append(contentsOf: fetched)
            hasMoreThreads = fetched.count >= threadPageSize
        }
    }

    /// New chat: clear the panel and start a fresh thread. A turn in progress
    /// is stopped first.
    public func newChat() async {
        guard await leaveThread() else { return }
        aiSession?.startNewThread()
        await refreshThreads()
    }

    /// Open a saved conversation by id. A turn in progress is stopped first,
    /// unless it is in that conversation.
    public func openThread(_ id: String) async {
        if isTurnInProgress, aiSession?.currentThreadID == id { return }
        guard await leaveThread() else { return }
        await aiSession?.openThread(id)
    }

    /// Delete a saved conversation, then refresh the list. A turn in progress
    /// in it is stopped first; one in another conversation goes on.
    public func deleteThread(_ id: String) async {
        if aiSession?.currentThreadID == id {
            guard await leaveThread() else { return }
        }
        await aiSession?.deleteThread(id)
        await refreshThreads()
    }

    /// Stops a turn in progress and waits until what it answered is saved, so
    /// the thread can change. False while a question or a report review waits
    /// for the user, who answers or cancels it there.
    private func leaveThread() async -> Bool {
        guard let aiSession else { return true }
        guard aiSession.canLeaveThread else { return false }
        aiSession.stopTurn()
        await aiSession.turnSaved()
        return aiSession.canChangeThread
    }

 /// Persisted per-connection AI preferences (+ consent).
    public struct AIConnectionSettings: Equatable, Sendable {
        public var enabled: Bool
        public var allowSampleRows: Bool
        public var autoApproveSelects: Bool
        public var consentGiven: Bool
        public var enabledMCPServers: Set<String>
        public var trustedMCPServers: Set<String>

        public init(
            enabled: Bool,
            allowSampleRows: Bool,
            autoApproveSelects: Bool,
            consentGiven: Bool,
            enabledMCPServers: Set<String> = [],
            trustedMCPServers: Set<String> = []
        ) {
            self.enabled = enabled
            self.allowSampleRows = allowSampleRows
            self.autoApproveSelects = autoApproveSelects
            self.consentGiven = consentGiven
            self.enabledMCPServers = enabledMCPServers
            self.trustedMCPServers = trustedMCPServers
        }
    }

    /// Store bridge (wired by the workspace). Keyed by profile — profileless
    /// quick-open connections stay in memory only.
    public var loadSettings: ((UUID) -> AIConnectionSettings?)?
    public var saveSettings: ((UUID, AIConnectionSettings) -> Void)?
    /// Says why the saved settings of a connection do not count, nil where
    /// they do.
    var settingsProblem: ((UUID) -> String?)?
    /// What it said when the settings were last read or saved.
    private(set) var settingsNote: String?
 /// Builds the local `graph_query` executor for a profile
 /// nil disables the tool (quick-open / no store). Wired by the
    /// workspace so this controller stays free of the graph module.
    public var makeGraphExecutor: ((UUID) -> (any AIToolExecutor)?)?

 // Per-connection settings. Changes persist unless restoring.
    public var enabledForConnection = false {
        didSet {
            // A turn goes on asking the tools until its answer is whole.
            if !enabledForConnection {
                aiSession?.stopTurn()
                paletteSession?.stopTurn()
            }
            persistSettings()
            schemaEmbeddingConsentChanged()
        }
    }
    public var allowSampleRows = false {
        didSet {
            executor?.options.allowSampleRows = allowSampleRows
            persistSettings()
        }
    }
    public var autoApproveSelects = true {
        didSet {
            executor?.options.autoApproveSelects = autoApproveSelects
            // Only the toggle sets this outside a restore, so it is a choice.
            if !isRestoring {
                storedAutoApproveSelects = autoApproveSelects
                ProductionAutoRun.recordChoice(
                    isProduction: isProduction, profileID: currentProfileID, defaults: .standard
                )
            }
            persistSettings()
        }
    }

    /// The auto-run value saved with this connection's settings, which only
    /// the toggle changes. On production `autoApproveSelects` can be off by
    /// default rather than by choice; saving that with another setting would
    /// keep auto-run off after the production label is removed.
    private var storedAutoApproveSelects = true

    private var consentGiven = false {
        didSet {
            persistSettings()
            schemaEmbeddingConsentChanged()
        }
    }

    /// Profile for persistence — nil for quick-open (memory only).
    private var currentProfileID: UUID?
    /// What the panel says about the database it works in. It is asked each
    /// time the panel is drawn: a `USE` can lead to tables of the same names,
    /// which do not bind the controller again.
    var databaseNote: (() -> String?)?
    /// Suppresses persistence while `bind` restores settings.
    private var isRestoring = false

    public private(set) var pendingApproval: PendingApproval?
    private var approvalContinuation: CheckedContinuation<WritePromptAnswer, Never>?
    private var approvalTimeoutTask: Task<Void, Never>?
    /// Set by an approval card's "Run All Safe" button: later statements this
    /// turn that are proven read-only skip the prompt instead of asking one
    /// by one (e.g. running many SELECTs from a tab). Reset at the start of
    /// every new user message so the trust never carries into a later,
    /// unrelated request. Writes, DDL and multi-statement text still prompt;
    /// `RunAllSafeTrust` decides what the trust covers and where the button
    /// appears.
    private var autoApproveSafeThisTurn = false

 // MCP: servers the user has enabled/trusted this session (in-memory
 // persistence is a follow-up) and the pending per-call approval.
    public var enabledMCPServers: Set<String> = []
    private var trustedMCPServers: Set<String> = []
    public private(set) var pendingMCPApproval: PendingMCPApproval?
    private var mcpApprovalContinuation: CheckedContinuation<Bool, Never>?
    private var mcpExecutor: MCPToolExecutor?
    private var capabilityHost: LocalCapabilityHost?
    @ObservationIgnored private(set) var toolRouter: ToolRouter?
 /// The curated MCP allowlist, for the settings UI.
    public let mcpAllowlist: [MCPServerManifest] = MCPAllowlist.bundled()

    public var draft = ""
 /// Set while the composer is editing a previously-sent message
    /// instead of drafting a new one — `prepareSend()` routes to
    /// `AISession.prepareEdit` and clears this the moment it's consumed.
    public var editingMessageID: UUID?
    public private(set) var balance: Balance?
    /// Throttle window for `refreshBalance` (below) after a turn that did not
    /// complete, which rarely changed the number. A completed turn always
    /// did, so it refreshes once whatever the window says.
    private static let quotaRefreshInterval: TimeInterval = 30
    private var lastQuotaRefreshAttempt: Date?
    /// The refresh after the last completed turn. One at a time: the next
    /// completed turn replaces it, since only the last figure is shown.
    private var completedTurnRefresh: Task<Void, Never>?
    private var completedTurns = 0

    /// The text after "/" while the composer is in command-palette mode, or
    /// nil when it isn't (draft doesn't start with "/", or a space has been
    /// typed — meaning the user is now typing the command's argument, not
    /// searching). Drives the dropdown in AIPanelView.
    public var commandQuery: String? {
        guard draft.hasPrefix("/"), !draft.dropFirst().contains(" ") else { return nil }
        return String(draft.dropFirst())
    }

    /// Commands to show in the dropdown for the current `commandQuery`.
    public var matchingCommands: [ChatCommand] { ChatCommands.matching(commandQuery ?? "") }

    /// The text after the last word-starting "@" in the draft, or nil if
 /// there isn't an open one — e.g. "show me
    /// @use" → "use". Triggers on a bare "@" (matching the common
    /// Slack/Notion convention the user expected, not the original "@{"
    /// design) but only when it starts a "word" — preceded by whitespace or
    /// the start of the draft — so an "@" embedded mid-word (an email
    /// address, "foo@bar") doesn't false-trigger. Closes once whitespace
    /// follows the "@" (the mention was either accepted already — the
    /// inserted `@{Name} ` always has a space after it — or abandoned).
    /// Unlike `commandQuery` (anchored at column 0), a mention can start
    /// anywhere, so this scans from the *end* of the draft backward for the
    /// closest "@". Not truly caret-aware — `TextField` doesn't expose
    /// cursor position to SwiftUI — so this assumes the trigger being typed
    /// is always the one nearest the end, same simplifying assumption
    /// `commandQuery` already makes for "/".
    public var artifactMentionQuery: String? {
        guard let atIndex = draft.range(of: "@", options: .backwards)?.lowerBound else { return nil }
        let beforeAt = draft[..<atIndex]
        if let precedingChar = beforeAt.last, !precedingChar.isWhitespace { return nil }
        let afterAt = draft[draft.index(after: atIndex)...]
        guard !afterAt.contains(where: \.isWhitespace) else { return nil }
        return String(afterAt)
    }

    /// Mention candidates for the current `artifactMentionQuery` — supplied
    /// by `WorkspaceViewModel.matchingArtifactMentions(query:)`, since this
    /// controller doesn't hold the workspace's artifacts/schema objects itself.
    public var matchingMentions: [ArtifactMentionItem] {
        guard let query = artifactMentionQuery else { return [] }
        return mentionCandidates?(query) ?? []
    }

    /// `windowStore` is that of the window's `WorkspaceViewModel`.
    public convenience init(license: LicenseManager, backendURL: URL?, windowStore: BerryStore?) {
        self.init(
            license: license, backendURL: backendURL,
            store: (try? StoreUpgrade.shared.open()) ?? windowStore ?? (try! BerryStore(path: ":memory:"))
        )
    }

    /// A controller on `store` instead of the default store, so a test never
    /// opens, migrates or writes the store of whoever runs it.
    init(license: LicenseManager, backendURL: URL?, store: BerryStore) {
        self.license = license
        self.licenseStatus = { license.status }
        self.backendURL = backendURL
        self.store = store
        self.conversationSaves = ConversationSaves(store: store)
        self.fetchBalance = { token, backendURL in
            await Balance.fetch(token: token, backendURL: backendURL) { pending in
                await license.noteAccountState(pending, answeredFor: token)
            }
        }
        Self.all.add(self)
        // Nothing else purges `ai_pending_interaction` rows past their
        // expiry — an interaction the user starts but never resumes (closes
        // the app, abandons the chat) would otherwise sit in store.sqlite
        // forever. Once per launch is enough: these are short-lived
        // (control receipts/pending confirmations), not something a
        // long-running session accumulates many of between restarts.
        _ = try? store.deleteExpiredPendingAIInteractions(nowUnix: Int64(Date().timeIntervalSince1970))
    }

    /// Whether the bound connection is labeled production, whatever its
    /// engine. The one predicate behind AI starting off, auto-run starting
    /// off and the production notices, so a document, search or vector
    /// connection gets the same defaults as a SQL one.
    public var isProduction: Bool { session?.isProduction ?? dataSourceSession?.isProduction ?? false }

    /// Pass-throughs for the view.
    public var isStreaming: Bool { aiSession?.isStreaming ?? false }
    /// A turn is streaming or still being saved.
    public var isTurnInProgress: Bool { aiSession?.isTurnInProgress ?? false }
    public var transcript: [AITurn] { aiSession?.transcript ?? [] }
    public var lastError: String? { aiSession?.lastError }
    /// Whether the conversation has messages that no cloud turn gets.
    var holdsOnDeviceMessages: Bool { aiSession?.holdsOnDeviceMessages ?? false }
    /// Conversations whose note about messages of this Mac was closed.
    private var closedOnDeviceNotes: Set<String> = []
    /// Whether the panel says that cloud AI does not get those messages.
    var showsOnDeviceNote: Bool {
        guard holdsOnDeviceMessages, !prefersOnDeviceModel() else { return false }
        guard let conversation = aiSession?.currentThreadID else { return true }
        return !closedOnDeviceNotes.contains(conversation)
    }

    func closeOnDeviceNote() {
        if let conversation = aiSession?.currentThreadID { closedOnDeviceNotes.insert(conversation) }
    }
    /// Whether the store refused messages that are still to be saved.
    public var hasUnsavedMessages: Bool { conversationSaves.isBehind }

    /// Mails a sign-in code to the signed-in account's email and moves the
    /// License sheet to the code step, after an AI request was refused with
    /// `signin_required`. Called only from the panel's "Sign In…" button,
    /// so a code is mailed only when the user asks for one.
    public func requestSignIn() async {
        await license.requireSignIn(email: license.payload?.email)
    }
    public var requiresClientUpdate: Bool { aiSession?.requiresClientUpdate ?? false }
    public var capabilityErrorLocalizationKey: String? {
        aiSession?.capabilityErrorLocalizationKey
    }
    public var controlDeliveryErrorLocalizationKey: String? {
        aiSession?.controlDeliveryErrorLocalizationKey
    }
    /// Enabled MCP servers whose tools the AI service refused on the latest
    /// turn. `setMCPServer` clears those refusals, so switching a server off
    /// or on removes the notice without waiting for another turn.
    public var mcpServersWithRejectedTools: [MCPServerManifest] {
        MCPAllowlist.serversWithRejectedTools(
            aiSession?.rejectedCapabilities ?? [], in: mcpAllowlist, enabled: enabledMCPServers
        )
    }
    public var runningTool: String? { aiSession?.runningTool }
    public var pendingReport: AISession.PendingReport? { aiSession?.pendingReport }
    public var pendingReportDraft: AISession.PendingReportDraft? {
        aiSession?.pendingReportDraft
    }
    /// The confirmed report and its (possibly since-invalidated)
    /// `report_ready_token` (Task 11) — survives past `pendingReport`'s own
    /// resolution so the user can keep reviewing it.
    public var confirmedReportDraft: AISession.ConfirmedReportDraft? {
        aiSession?.confirmedReportDraft
    }
    /// The confirmed draft's live, digest-matching `report_ready_token`, or
    /// nil — the only "is it ready" signal (Task 11); never a separate flag.
    public var reportReadyToken: String? { aiSession?.reportReadyToken }
    /// The conversation summary the user reviews *before* consenting to
    /// attach it (Task 12) — the same bytes the confirmation binds and the
    /// submission sends.
    public var reportContextSummary: String? { aiSession?.reportContextSummary }
    public var isPreparingReportContextSummary: Bool {
        aiSession?.isPreparingReportContextSummary ?? false
    }
    public var reportContextSummaryUnavailable: Bool {
        aiSession?.reportContextSummaryUnavailable ?? false
    }
    /// Set synchronously (before the `Task` in `submitConfirmedReport()`) so
    /// this reports `.submitting` instantly — `AISession`'s own
    /// `reportSubmissionState` only flips once that Task gets its MainActor
    /// turn, which otherwise reads as "Send Report needs multiple clicks."
    /// Cleared once the Task's `await` returns, letting the real state
    /// (`.submitted`/`.failed`) show through.
    private var isSubmittingReportLocally = false
    /// Same idea as `isSubmittingReportLocally`, for the four resolve
    /// actions below (`resolveReport`/`resolveReportDraft`/
    /// `resolveClarification`) — `AISession.isInteractionResolving` is
    /// correct but, like `reportSubmissionState`, only updates once its
    /// Task is scheduled.
    private var isResolvingLocally = false

    public var reportSubmissionState: AISession.ReportSubmissionState {
        isSubmittingReportLocally ? .submitting : (aiSession?.reportSubmissionState ?? .idle)
    }
    public var pendingClarification: AISession.PendingClarification? {
        aiSession?.pendingClarification
    }
    public var isInteractionPending: Bool {
        aiSession?.isInteractionPending ?? false
    }
    public var isInteractionResolving: Bool {
        isResolvingLocally || (aiSession?.isInteractionResolving ?? false)
    }
    /// Whether another conversation can be shown now, once a turn in progress
    /// is stopped.
    public var canLeaveThread: Bool {
        aiSession?.canLeaveThread ?? true
    }
    /// Messages typed while a turn/interaction was still in flight — queued,
    /// not lost, and run automatically as each earlier one finishes.
    public var queuedMessages: [String] {
        aiSession?.queuedMessages ?? []
    }

    /// Cancels one queued message before it drains — see
    /// `AISession.removeQueuedMessage(at:)`.
    public func removeQueuedMessage(at index: Int) {
        aiSession?.removeQueuedMessage(at: index)
    }

    public func resolveReport(confirmed: Bool, attachContext: Bool) {
        guard !isResolvingLocally else { return }
        isResolvingLocally = true
        Task { [weak self] in
            await self?.aiSession?.resolveReport(
                confirmed: confirmed, attachContext: attachContext
            )
            self?.isResolvingLocally = false
        }
    }

    public func updateReportAttachContext(_ value: Bool) {
        aiSession?.updateReportAttachContext(value)
    }

    /// Fetches the conversation summary the attach-context choice would send,
    /// so the user reviews the real scope before confirming (Task 12).
    public func prepareReportContextSummary() {
        Task { [weak self] in
            await self?.aiSession?.prepareReportContextSummary()
        }
    }

    /// The explicit submit action (Task 12) — the only path from this client
    /// to `POST /v1/agent/report`, never triggered by readiness alone.
    public func submitConfirmedReport() {
        guard !isSubmittingReportLocally else { return }
        isSubmittingReportLocally = true
        Task { [weak self] in
            await self?.aiSession?.submitConfirmedReport()
            self?.isSubmittingReportLocally = false
        }
    }

    /// Lets the user revise the agent's canonical draft before confirming (Task 11).
    public func updateReportDescription(_ text: String) {
        aiSession?.updateReportDescription(text)
    }

    /// Edits the already-confirmed draft (Task 11) — invalidates
    /// `reportReadyToken` until the text matches what it was minted for again.
    public func updateConfirmedReportDraftText(_ text: String) {
        aiSession?.updateConfirmedReportDraftText(text)
    }

    /// Flips the attach-context choice on an already-confirmed draft (Task
    /// 11) — also invalidates `reportReadyToken` until reverted.
    public func updateConfirmedReportDraftAttachContext(_ value: Bool) {
        aiSession?.updateConfirmedReportDraftAttachContext(value)
    }

    /// Discards the confirmed draft (Task 11) — no submission step to
    /// cancel here (Task 12 owns that), just the local bookkeeping.
    public func dismissConfirmedReportDraft() {
        aiSession?.dismissConfirmedReportDraft()
    }

    public func resolveReportDraft(confirmed: Bool, attachContext: Bool) {
        guard !isResolvingLocally else { return }
        isResolvingLocally = true
        Task { [weak self] in
            await self?.aiSession?.resolveReportDraft(
                confirmed: confirmed, attachContext: attachContext
            )
            self?.isResolvingLocally = false
        }
    }

    public func updateReportDraftAttachContext(_ value: Bool) {
        aiSession?.updateReportDraftAttachContext(value)
    }

    public func resolveClarification(_ resolution: AISession.ClarificationResolution) {
        guard !isResolvingLocally else { return }
        isResolvingLocally = true
        Task { [weak self] in
            await self?.aiSession?.resolveClarification(resolution)
            self?.isResolvingLocally = false
        }
    }

    /// Whether a connection's table and view names may be sent to the backend
    /// to be embedded for `search_schema`: only for the connection the panel
    /// is bound to, with the panel ready (AI enabled for the connection and
    /// its metadata policy accepted, the same condition a chat request meets),
    /// under a licence that unlocks AI, and with the on-device model not
    /// selected. A ready panel does not imply the licence: an expired trial
    /// still reaches it to show its top-up prompt, and Apple Intelligence
    /// stands in for a licence only for the on-device model.
    nonisolated static func allowsSchemaEmbedding(
        profileID: UUID, currentProfileID: UUID?, availability: Availability, license: LicenseStatus, onDevice: Bool
    ) -> Bool {
        currentProfileID == profileID && availability == .ready && license.isEntitled && !onDevice
    }

    /// Whether the connection's names may be embedded now. Asked again before
    /// every batch of a drain, so it builds nothing.
    public func allowsSchemaEmbedding(profileID: UUID) -> Bool {
        Self.allowsSchemaEmbedding(
            profileID: profileID, currentProfileID: currentProfileID, availability: availability,
            license: licenseStatus(), onDevice: UserDefaults.standard.bool(forKey: AppPreference.usesOnDeviceModel)
        )
    }

    /// A transport for the requests of one embedding drain. Its URL session
    /// is the drain's: every batch sends through it, and releasing it when
    /// the drain ends invalidates the session once its requests are done.
    public func makeSchemaEmbeddingTransport() -> SchemaEmbeddingTransport {
        let client = AIClient(
            baseURL: backendURL,
            token: apiToken,
            reauthenticate: { [license] in await license.syncFromBackend() }
        )
        return SchemaEmbeddingTransport(transport: client, release: { client.invalidateSession() })
    }

    /// Called with the bound connection's profile when something that decides
    /// whether its names may be embedded changes, so a drain in progress stops
    /// at once rather than at its next batch, and one starts when the names
    /// may now be embedded.
    public var onSchemaEmbeddingConsentChange: ((UUID) -> Void)?

    /// The on-device toggle is stored in the panel or in Settings, and the
    /// workspace reports a change here.
    public func onDeviceModelChanged() {
        schemaEmbeddingConsentChanged()
    }

    /// Restoring a connection's saved settings is not a change of mind.
    private func schemaEmbeddingConsentChanged() {
        guard !isRestoring, let currentProfileID else { return }
        onSchemaEmbeddingConsentChange?(currentProfileID)
    }

    /// True once an AI session exists — false when there is no connection or no
    /// token yet. Used to rebuild after a license activation without disrupting
    /// an already-running conversation.
    public var isBuilt: Bool { aiSession != nil }

 /// the real gate is the credit balance now, not the license
    /// status — a `.trialExpired` device (trial fully lapsed, never topped
    /// up) still reaches `.ready` so it can see the "insufficient_credit"
    /// error bar and its "Add Credit" CTA, instead of being blocked outright
    /// with no path forward except this same sheet. Only `.none` (nothing
    /// ever activated at all) blocks the panel.
    public var availability: Availability {
        guard session != nil || dataSourceSession != nil else { return .noConnection }
        if case .none = licenseStatus(), !appleIntelligenceGranted { return .unlicensed }
        guard enabledForConnection else { return .disabledForConnection }
        guard consentGiven else { return .needsConsent }
        return .ready
    }

 /// True when Apple Intelligence access — not a real
    /// license/trial — has been granted and is currently usable. Re-evaluated
    /// live, not cached, off `license.status` and
    /// `AppleFoundationProvider.isAvailable()`.
    ///
    /// Deliberately independent of the on-device toggle: the toggle lives
    /// inside the panel this property gates, so coupling them would lock a
    /// user out with no way back to the toggle once it's off.
    public var appleIntelligenceGranted: Bool {
        guard case .none = licenseStatus() else { return false }
        return AppleIntelligenceAccess.isGranted && onDeviceModelAvailable()
    }

    /// The installed license's status. Replaceable so tests can take the
    /// licensed routes: a real license needs a signed license file and a
    /// Keychain token, neither of which a test may write.
    var licenseStatus: () -> LicenseStatus

    /// The AI service's bearer token, read again for every request so a token
    /// replaced after a re-sync is picked up. Replaceable so a test never
    /// reads the login Keychain, where `LicenseManager.apiToken()` looks.
    var apiToken: @Sendable () -> String? = { LicenseManager.apiToken() }

    /// Fetches the AI balance the panel's footer shows, and reports a pending
    /// account deletion to the license manager. Replaceable so a test that
    /// binds the panel sends no request to the AI service.
    var fetchBalance: @Sendable (_ token: String, _ backendURL: URL) async -> Balance?

    /// Waits until the server has booked a completed turn. It does so just
    /// after it closed the stream, and sends nothing when it has, so a
    /// balance read right at the end would still be the old one. Replaceable
    /// so a test decides when the wait is over.
    var turnBooked: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 2_000_000_000) }

    /// Whether Apple's on-device model can run on this Mac, and the model a
    /// local turn runs on. Replaceable so tests can exercise the on-device
    /// routes on machines without Apple Intelligence, which include the CI
    /// runners.
    var onDeviceModelAvailable: () -> Bool = { AppleFoundationProvider.isAvailable() }
    /// Read when it cannot, for what the panel says then.
    var onDeviceModelReadiness: () -> AppleFoundationProvider.Readiness = { AppleFoundationProvider.readiness() }
    /// The setting is one for the whole app, which other tests change.
    var prefersOnDeviceModel: () -> Bool = { UserDefaults.standard.bool(forKey: AppPreference.usesOnDeviceModel) }
    var makeOnDeviceProvider: () -> any LocalCompletionProvider = { AppleFoundationProvider() }

    // MARK: - Bind to the active session

    /// What a conversation is stored under. "Yes, run it" means another table
    /// in another database, so each one has conversations of its own; those
    /// of the connection's own database keep the key of earlier versions.
    static func connectionKey(profileID: UUID?, database: String?) -> String? {
        guard let profileID else { return nil }
        guard let database else { return profileID.uuidString }
        return "\(profileID.uuidString)/\(database)"
    }

    /// Rebuilds the AI session for a (possibly nil) workspace connection.
 /// Restores this connection's saved AI settings (+ consent), or
 /// applies defaults — AI off by default on production.
    ///
    /// - Parameter database: the one the window is for, when it is not the
    ///   connection's own.
    public func bind(
        session: Session?,
        dataSourceSession: DataSourceSession? = nil,
        collections: [CollectionRef] = [],
        catalog: SchemaCatalog?,
        objects: [SchemaObject],
        profileID: UUID?,
        database: String? = nil
    ) {
        // WorkspaceView calls bind() on every schema change too (objects/
        // collections), not just connection switches — including ones the
        // AI's own write tool calls trigger via onRefreshSchema. A schema-only
        // refresh on the SAME connection must not tear down an in-flight turn
        // or silently deny a pending approval the user is currently looking
        // at: the executor already reads live from the same SchemaCatalog
        // actor, so there's nothing here that actually needs rebuilding.
        // Only a genuine connection switch should reach the teardown below.
        let sameConnection = self.session?.id == session?.id
            && self.dataSourceSession?.id == dataSourceSession?.id
            && aiSession != nil
        if sameConnection {
            currentProfileID = profileID
            return
        }

        // The turn's tools belong to the previous connection, and its answer
        // would be written into a session no panel shows any more.
        aiSession?.stopTurn()
        paletteSession?.stopTurn()
        // Abandon any approval left pending on the previous connection.
        abandonApprovals()
        askedNames = []

        self.session = session
        self.dataSourceSession = dataSourceSession
        currentProfileID = profileID
        balance = nil

        // Restore saved settings without persisting them back.
        isRestoring = true
        let saved = profileID.flatMap { loadSettings?($0) }
        let acceptedVersion = profileID.map { UserDefaults.standard.integer(forKey: Self.consentVersionKey($0)) } ?? 0
        let hasAgreed = (saved?.consentGiven ?? false) && acceptedVersion >= Self.consentVersion
        consentGiven = hasAgreed
        // The switch means what the text said when it was turned on. A later
        // text can put more under it, so it is asked for with the text.
        allowSampleRows = hasAgreed && (saved?.allowSampleRows ?? false)
        restore(saved)
        // Off by default on production when nothing is stored.
        let hasConnection = session != nil || dataSourceSession != nil
        enabledForConnection = saved?.enabled ?? (hasConnection && !isProduction)
        isRestoring = false
        settingsNote = profileID.flatMap { settingsProblem?($0) }

        guard session != nil || dataSourceSession != nil else {
            aiSession = nil
            executor = nil
            return
        }

        let isNoSQL = dataSourceSession != nil
        let dialect: String
        let digest: String
        if let dataSourceSession {
            dialect = Self.dialectString(for: dataSourceSession.kind)
            digest = Self.digestCollections(collections)
        } else if let session {
            dialect = session.config.driver.rawValue
            digest = Self.digest(objects)
        } else {
            aiSession = nil
            executor = nil
            return
        }
        let collectionNames = collections.map(\.name)
        let schemaNames = isNoSQL ? collectionNames : objects.flatMap { [$0.name, $0.database, $0.catalog].compactMap(\.self) }

        // Asked at every call: a question about an error or a screen can come
        // at any time. Without the panel nothing tells that there was none.
        let withoutValues: (String) -> String? = { [weak self] text in
            guard let self else { return "" }
            return holdsMaskedQuestion ? masked(text, schemaNames) : nil
        }
        let withoutValuesInHistory: (String) -> String? = { [weak self] text in
            guard let self else { return "" }
            return holdsMaskedQuestion ? masked(text, schemaNames, ofHistory: true) : nil
        }

        let skillExecutor = SkillToolExecutor(directory: Self.skillsDirectory)
        let uiGraphExecutor = UIGraphToolExecutor(
            store: store, profileID: currentProfileID, hidesTitles: { [weak self] in self?.holdsMaskedQuestion ?? true },
            snapshot: { [weak self] in self?.uiGraphSnapshot?() }
        )
        var routes: [String: any AIToolExecutor] = [
            "list_skills": skillExecutor,
            "load_skill": skillExecutor,
 // Tab/pane awareness — deliberately
            // registered unconditionally, unlike graph_query/get_stats below:
 // this is base "ai" capability, not Intelligence-tier.
            "get_ui_state": uiGraphExecutor,
            "query_ui_graph": uiGraphExecutor,
        ]

        if session != nil || dataSourceSession != nil {
            let gate = ApprovalGateAdapter(controller: self)
            let routeAutomaticRuns: @MainActor (Session) async -> ReadOnlyRoute = { [weak self] session in
                guard let self else { return ReadOnlyRoute.withoutConnections(for: session) }
                return await self.automaticRunRoute(for: session)
            }
            let executor = QueryToolExecutor(
                session: isNoSQL ? nil : session,
                catalog: isNoSQL ? nil : catalog,
                gate: gate,
                options: .init(allowSampleRows: allowSampleRows, autoApproveSelects: autoApproveSelects),
                onPropose: { [weak self] sql, title in
                    guard let self else { return }
                    // It was made without the comments and values of the tab,
                    // so it does not take the place of them.
                    if holdsMaskedQuestion { createDebugTab?(sql, title) } else { onPropose?(sql, title) }
                },
                readActiveTab: { [weak self] in
                    guard let self, let tab = readActiveTab?() else { return nil }
                    guard holdsMaskedQuestion else { return tab }
                    // The places are those of the text in the editor.
                    return ActiveTabSnapshot(
                        tabID: tab.tabID, tabTitle: tab.tabTitle, text: masked(tab.text, schemaNames), cursorLocation: 0,
                        selectedRange: NSRange(), pane: tab.pane
                    )
                },
                readAnyTab: { [weak self] request in
                    // A request that is still under way when the assistant is
                    // turned off, or when its texts have to be agreed to again.
                    guard let self, enabledForConnection, consentGiven else { return nil }
                    let isMasked = holdsMaskedQuestion
                    var access = TabAccess(givesRows: allowSampleRows && !isMasked, keepsOwnText: !isMasked)
                    if isMasked { access.names = askedNames }
                    // The on-device loop cuts a longer answer, and with it
                    // where the next part begins. The top of a part and its
                    // entries each take up to the limit.
                    if sendRoute == .onDevice { access.limit = LocalAgentLoop.maxToolResultChars * 3 / 8 }
                    return readTab?(request, access)
                },
                readOpenTabs: { [weak self] in
                    guard let self, let tabs = readOpenTabs?() else { return nil }
                    guard holdsMaskedQuestion else { return tabs }
                    return OpenTabsSnapshot(panes: tabs.panes.map { pane in
                        OpenTabsSnapshot.Pane(
                            id: pane.id, number: pane.number, focused: pane.focused, kind: pane.kind,
                            title: KeptTitle.of(pane.title, kind: pane.kind),
                            sql: pane.sql.map { self.masked($0, schemaNames) }
                        )
                    })
                },
                activeTabStatements: { [weak self] which in
                    guard let self else { return [] }
                    if holdsMaskedQuestion { throw TabIsNotRead() }
                    return try activeTabStatements?(which) ?? []
                },
                createDebugTab: { [weak self] sql, title in self?.createDebugTab?(sql, title) },
                openMermaidTab: { [weak self] diagram, title in self?.openMermaidTab?(diagram, title) },
                executeStatement: { [weak self] sql, lease, autoRun, card in
                    await self?.runDirectStatement(sql, lease: lease, autoRun: autoRun, card: card) ?? .denied
                },
                directStatementDanger: { [weak self] sql in self?.directStatementDanger(sql) ?? .safe },
                isReadOnlyStore: dataSourceSession?.protection.isReadOnly ?? false,
                directStatementIsRefused: { [weak self] sql in
                    guard let store = self?.dataSourceSession else { return false }
                    return AIDataSourceStatement.isRefused(sql, on: store)
                },
                listCollections: { collectionNames },
                store: store,
                profileID: currentProfileID,
                resolveArtifactID: { [weak self] tabID in self?.resolveArtifactID?(tabID) },
                linkArtifact: { [weak self] tabID, artifactID in self?.linkArtifact?(tabID, artifactID) },
                withoutValues: withoutValues,
                readOnlyRoute: routeAutomaticRuns,
                planRouter: { [weak self] in self?.planRouter },
                onProposalPart: { [weak self] part in
                    // The whole statement is refused when it has words that
                    // stand for a value, so no part of one is shown before.
                    guard let self, !holdsMaskedQuestion else { return }
                    onProposalPart?(part)
                }
            )
            self.executor = executor
        } else {
            self.executor = nil
        }

 // Register graph_query alongside the SQL tools in one AISession
 // when a DSG is available for this profile; otherwise the SQL
        // executor stands alone. DSG is SQL-only (!isNoSQL).
 // Skills are always available; graph_query only with a DSG.
        if !isNoSQL, let profileID = currentProfileID, let graphExecutor = makeGraphExecutor?(profileID) {
            (graphExecutor as? GraphToolExecutor)?.withoutValues = withoutValuesInHistory
            routes["graph_query"] = graphExecutor
            routes["get_stats"] = graphExecutor
 // preview_migration — same
            // Intelligence-tier availability as graph_query/get_stats, since
            // it compares against the same harvested DSG.
            routes["preview_migration"] = PreviewMigrationToolExecutor(previewNewColumn: { [weak self] table, column in
                await self?.previewNewColumn?(table, column) ?? nil
            })
 // simulate_impact — same
            // Intelligence-tier availability, since it also reads the
            // harvested DSG (plus query history).
            routes["simulate_impact"] = SimulateImpactToolExecutor(simulateImpact: { [weak self] table in
                await self?.simulateImpact?(table) ?? nil
            }, withoutValues: withoutValuesInHistory)
 // get_daily_review — same
            // Intelligence-tier availability as the other bridges here.
            routes["get_daily_review"] = GetDailyReviewToolExecutor(
                maybeGenerateDailyReview: { [weak self] in await self?.maybeGenerateDailyReview?() },
                latestDailyReview: { [weak self] in self?.latestDailyReview?() }
            )
        }
        // Read fresh on every request, and re-synced against the backend once
        // on a 401 (AIClient's own retry-once), so a token lost to a Keychain
        // reset or an in-memory backend restart is silently repaired instead
        // of surfacing "Your session has expired" while the license itself is
        // still perfectly valid.
        let transport = AIClient(
            baseURL: backendURL,
            token: apiToken,
            reauthenticate: { [license] in await license.syncFromBackend() },
 // AI Database Coach — a global preference,
            // not per-connection (how the user likes things explained
            // doesn't change with which database they're looking at), same
            // key `ExplanationLevelPicker` writes.
            detailLevel: { UserDefaults.standard.string(forKey: AppPreference.explanationLevel) },
 // the user's chosen AI model, same @AppStorage key
            // AIPanelView's model picker writes. Empty string (the default)
            // is read back here too, so guard against sending a blank field.
            model: {
                let value = UserDefaults.standard.string(forKey: "berry.ai.model")
                return value?.isEmpty == false ? value : nil
            }
        )
        // search_conversation runs entirely local now — no gateway
        // interception needed, just another client-executed tool like graph_query.
        routes["search_conversation"] = SearchConversationToolExecutor(
            store: store, transport: transport, currentThreadID: { [weak self] in self?.aiSession?.currentThreadID }
        )
 // search_schema — deliberately reads the
        // ungated `objects`/`collections` snapshot (base sidebar data, always
        // populated), NOT the Intelligence-gated harvested DSG, so this stays
        // base "ai" capability like search_conversation rather than inheriting
        // graph_query's tier gate.
        routes["search_schema"] = SchemaSearchToolExecutor(
            store: store, transport: transport,
            profileID: { [weak self] in self?.currentProfileID },
            candidateNames: {
                isNoSQL ? collectionNames : objects.filter(\.kind.isRelational).map(\.name)
            }
        )
 // get_slow_queries — reads query_history, base
        // "ai" tier like History itself, available for SQL and NoSQL alike.
        routes["get_slow_queries"] = GetSlowQueriesToolExecutor(slowestQueries: { [weak self] limit in
            self?.slowestQueries?(limit) ?? []
        }, isRequest: { isNoSQL || StoredRequest.isOne($0) }, withoutValues: withoutValuesInHistory)
 // skill:<name> and mcp:<server>:<tool> route by prefix.
        capabilityHost?.invalidate()
        if let old = mcpExecutor { Task { await old.disconnectAll() } }
        let mcpExecutor = MCPToolExecutor(gate: MCPApprovalAdapter(controller: self))
        self.mcpExecutor = mcpExecutor
        let toolRouter = ToolRouter(
            routes: routes,
            prefixRoutes: [("skill:", skillExecutor), ("mcp:", mcpExecutor)],
            fallback: executor,
            refusal: { [weak self] call in self?.refusal(of: call, schemaNames) }
        )
        self.toolRouter = toolRouter
        let capabilityHost = LocalCapabilityHost(executor: toolRouter)
        self.capabilityHost = capabilityHost
        let toolExecutor: any AIToolExecutor = capabilityHost
        let connectionKey = Self.connectionKey(profileID: currentProfileID, database: database)
        let existingThreadID = aiSession?.currentThreadID
        let existingDialect = aiSession?.currentDialect
        let existingConnectionKey = aiSession?.currentConnectionKey
        let existingTranscript = aiSession?.transcript ?? []
        aiSession = AISession(
            transport: transport,
            executor: toolExecutor,
            dialect: dialect,
            connectionKey: connectionKey,
            schemaDigest: digest,
            store: store,
            saves: conversationSaves,
            skills: skillExecutor
        )
        // Only graft the previous AISession's in-memory transcript across a
        // rebuild when it's provably the SAME connection (e.g. a reconnect
        // that minted a fresh Session.id — ConnectionManager.open always
        // does) reconnecting mid-session, not a genuine switch to a
        // different connection or database. Matching on `dialect` alone let two
        // different connections of the same dialect (e.g. two Postgres
        // servers) bleed one's chat into the other's the instant the user
        // switched. `existingConnectionKey` is nil for profileless
        // quick-open connections, so those never graft across a switch
        // either — consistent with quick-open getting no persistent AI
        // identity anywhere else in this controller.
        if let existingConnectionKey, existingConnectionKey == connectionKey,
            existingDialect == dialect, let existingThreadID {
            aiSession?.loadThread(id: existingThreadID, turns: existingTranscript)
        }
        aiSession?.onTurnAdmitted = { [weak self] in self?.onTurnAdmitted?() }
        aiSession?.allowsNetworkRetry = { [weak self] in self?.sendRoute == .backend }
        if let aiSession { refreshBalance(afterTurnsOf: aiSession) }

 // Spawn enabled MCP servers in the background; their tools appear
        // on the next turn once tools/list returns.
        let enabled = enabledMCPServers
        Task { await mcpExecutor.connect(mcpAllowlist, enabled: enabled) }
        // Populate history immediately after session is built so the
 // history menu is non-empty even before the user opens it.
        Task { await refreshThreads(autoLoadLatest: true) }
 // Same for the balance footer: otherwise it showed nothing
        // at all until the user's first send completed — it must be visible
        // as soon as the panel is usable, not just after a message round trip.
        Task { await refreshBalance(force: true) }
    }

 /// AI Command Palette NL routing: a
    /// dedicated AI turn whose executor is deliberately narrow — UI
    /// navigation (`perform_ui_action`) plus the read-only analysis bridges
    /// already built for chat (`get_slow_queries`/`graph_query`/`get_stats`/
    /// `simulate_impact`/`preview_migration`), never `run_sql`/`propose_sql`/
    /// write tools — regardless of the model's system prompt, it has no
    /// mutating capability to misuse, so this needs no separate
    /// narrow-system-prompt backend mode ("cheapest implementation" per the
    /// doc). This is what lets "impact of dropping X"/"optimize this
 /// table"/"show slow queries" actually investigate
    /// instead of only opening a blank panel. The on-device model gets
    /// navigation and the slow queries only.
    /// Cancelling the task that awaits this stops the turn.
    /// Runs as its own `AISession`/thread rather than the panel's main one,
    /// so it costs the same as one ordinary chat turn (per the doc) without
    /// splicing routing exchanges into the user's actual conversation
    /// history. Reports whether a UI action actually fired, so the palette
    /// can dismiss deterministically without parsing the model's reply, and
    /// the model's final text for display otherwise.
    ///
    /// The query passes the same gate as a message sent from the panel,
    /// `sendRoute`: a license or Apple Intelligence access, AI on for this
    /// connection, its consent given, and the on-device model when it is
    /// preferred. Holding an API token is no gate: the
    /// on-device model needs none, and a debug build always has one.
    public func routeCommandPaletteQuery(_ text: String) async -> CommandPaletteOutcome {
        let route = sendRoute
        switch route {
        case let .closed(reason):
            return .gateClosed(reason)
        case .noCloudAccess:
            return .reply(LicenseWording.noCloudAccessFromSettings())
        case .onDeviceUnavailable:
            return .reply(onDeviceUnavailableText)
        case .onDevice, .backend:
            break
        }
        let entryExecutor = PerformUIActionToolExecutor(currentEntries: { [weak self] in
            self?.uiActionEntries?() ?? []
        })
        let isNoSQL = dataSourceSession != nil
        var routes: [String: any AIToolExecutor] = [
            "perform_ui_action": entryExecutor,
            "get_slow_queries": GetSlowQueriesToolExecutor(slowestQueries: { [weak self] limit in
                self?.slowestQueries?(limit) ?? []
            }, isRequest: { isNoSQL || StoredRequest.isOne($0) }),
        ]
 // Read-only analysis bridges — SQL-only, same as the
        // main chat session's own gating for these tools.
        if !isNoSQL, let profileID = currentProfileID, let graphExecutor = makeGraphExecutor?(profileID) {
            routes["graph_query"] = graphExecutor
            routes["get_stats"] = graphExecutor
            routes["simulate_impact"] = SimulateImpactToolExecutor(simulateImpact: { [weak self] table in
                await self?.simulateImpact?(table) ?? nil
            })
            routes["preview_migration"] = PreviewMigrationToolExecutor(previewNewColumn: { [weak self] table, column in
                await self?.previewNewColumn?(table, column) ?? nil
            })
        }
        let router = ToolRouter(routes: routes)
        let transport = AIClient(
            baseURL: backendURL,
            token: apiToken,
            reauthenticate: { [license] in await license.syncFromBackend() }
        )
        let dialect: String
        if let dataSourceSession {
            dialect = Self.dialectString(for: dataSourceSession.kind)
        } else if let session {
            dialect = session.config.driver.rawValue
        } else {
            dialect = "postgres"
        }
        let routingSession = AISession(
            transport: transport, executor: router,
            dialect: dialect, schemaDigest: "command-palette", store: store, saves: conversationSaves
        )
        routingSession.onTurnStopped = { [weak self] in self?.refreshBalance(afterStop: $0) }
        paletteSession = routingSession
        if route == .onDevice {
            await routingSession.sendLocal(text, provider: makeOnDeviceProvider())
        } else {
            await routingSession.send(text)
        }
        if entryExecutor.didPerform { return .performed }
        let answer = routingSession.transcript.last(where: { $0.role == .assistant })?.text
        // A failed on-device turn keeps what was written before, or nothing.
        if route == .onDevice, let error = routingSession.lastError {
            let parts = [answer ?? "", AIPanelView.displayError(for: error)]
            return .reply(parts.filter { !$0.isEmpty }.joined(separator: "\n\n"))
        }
        return .reply(answer)
    }

    /// What became of a command palette query. Sendable because the palette
    /// awaits it through a nonisolated closure, which Swift 6.1 rejects for a
    /// non-Sendable result.
    public enum CommandPaletteOutcome: Equatable, Sendable {
        /// A UI action ran; the palette closes.
        case performed
        /// The model answered without acting, or the query could not be
        /// sent; the palette shows the text, or a fallback when nil.
        case reply(String?)
        /// The AI gate is closed for the reason given. Nothing was sent; the
        /// AI panel opens, since it is where that reason is explained and
        /// resolved.
        case gateClosed(Availability)
    }

 /// Enable/disable an allowlisted MCP server and reconnect so its tools
    /// (dis)appear. In-memory this session.
    public func setMCPServer(_ id: String, enabled: Bool) {
        if enabled { enabledMCPServers.insert(id) } else { enabledMCPServers.remove(id) }
        persistSettings()
        reconnectMCPServers()
    }

    private func reconnectMCPServers() {
        aiSession?.clearRejectedCapabilities()
        guard let mcpExecutor else { return }
        let servers = enabledMCPServers
        Task {
            await mcpExecutor.disconnectAll()
            await mcpExecutor.connect(mcpAllowlist, enabled: servers)
        }
    }

    // MARK: - Consent + send

 /// Accept the metadata policy and turn AI on for this connection.
    public func giveConsentAndEnable() {
        if let currentProfileID {
            UserDefaults.standard.set(Self.consentVersion, forKey: Self.consentVersionKey(currentProfileID))
        }
        enabledForConnection = true
        consentGiven = true
    }

    /// Version of the consent screen's text, raised when the text changes in
    /// a way a user who already accepted must see. An acceptance stored with
    /// an older version, or with none, counts as not given, so the screen
    /// shows again for that connection.
    static let consentVersion = 3

    /// The accepted version is kept in user defaults per connection profile,
    /// beside the acceptance in the store, so the store needs no migration.
    static func consentVersionKey(_ profileID: UUID) -> String {
        "berry.ai.consentVersion.\(profileID.uuidString)"
    }

    /// Persists the current settings for the active profile (no-op while
    /// restoring or for a profileless quick-open connection).
    private func persistSettings() {
        guard !isRestoring, let profileID = currentProfileID else { return }
        let settings = AIConnectionSettings(
            enabled: enabledForConnection,
            allowSampleRows: allowSampleRows,
            autoApproveSelects: storedAutoApproveSelects,
            consentGiven: consentGiven,
            enabledMCPServers: enabledMCPServers,
            trustedMCPServers: trustedMCPServers
        )
        saveSettings?(profileID, settings)
        settingsNote = settingsProblem?(profileID)
        for other in Self.all.allObjects where other !== self && other.currentProfileID == profileID { other.take(settings) }
    }

    /// The panels of all windows. Several can show the same connection, whose
    /// settings are the same in each.
    private static let all = NSHashTable<AIPanelController>.weakObjects()

    /// Applies what was set for this connection in another window.
    private func take(_ settings: AIConnectionSettings) {
        let mayEmbed = enabledForConnection && consentGiven
        let changesServers = enabledMCPServers != settings.enabledMCPServers
        isRestoring = true
        restore(settings)
        consentGiven = settings.consentGiven
        allowSampleRows = settings.allowSampleRows
        enabledForConnection = settings.enabled
        isRestoring = false
        settingsNote = currentProfileID.flatMap { settingsProblem?($0) }
        if changesServers { reconnectMCPServers() }
        if mayEmbed != (enabledForConnection && consentGiven) { schemaEmbeddingConsentChanged() }
    }

    /// The settings that no consent stands above, `saved` or the defaults.
    private func restore(_ saved: AIConnectionSettings?) {
        // The store's own default for a connection with nothing saved yet.
        storedAutoApproveSelects = saved?.autoApproveSelects ?? true
        autoApproveSelects = ProductionAutoRun.restored(
            stored: saved?.autoApproveSelects, isProduction: isProduction, profileID: currentProfileID, defaults: .standard
        )
        enabledMCPServers = saved?.enabledMCPServers ?? []
        trustedMCPServers = saved?.trustedMCPServers ?? []
    }

    /// Where a prompt typed into the panel or the command palette may go.
    enum SendRoute: Equatable {
        /// The panel's gate is closed for this reason; nothing may be sent.
        case closed(Availability)
        /// Apple's on-device model; nothing is sent to BerryDB's AI service.
        case onDevice
        /// BerryDB's AI service.
        case backend
        /// The on-device model is turned on and this Mac cannot run it now.
        case onDeviceUnavailable
        /// Apple Intelligence access without a license or trial, and the
        /// on-device model turned off: there is nowhere to send it.
        case noCloudAccess
    }

    /// An expired trial or plan still goes to the backend, whose refusal
    /// carries the top-up prompt the panel shows. A preferred on-device model
    /// wins over any license, as the toggle says, also while it cannot run:
    /// macOS can turn Apple Intelligence off, and what was typed for this Mac
    /// goes to no other place because of that.
    nonisolated static func sendRoute(
        availability: Availability, license: LicenseStatus, onDevicePreferred: Bool, onDeviceAvailable: Bool = true
    ) -> SendRoute {
        guard availability == .ready else { return .closed(availability) }
        if onDevicePreferred { return onDeviceAvailable ? .onDevice : .onDeviceUnavailable }
        if case .none = license { return .noCloudAccess }
        return .backend
    }

    /// The route for a prompt sent now. The on-device toggle is read here and
    /// not in `availability`, since gating the panel on it would also hide
    /// the settings menu that holds the toggle.
    var sendRoute: SendRoute {
        Self.sendRoute(
            availability: availability, license: licenseStatus(),
            onDevicePreferred: prefersOnDeviceModel(), onDeviceAvailable: onDeviceModelAvailable()
        )
    }

    static func answer(whileModelIs readiness: AppleFoundationProvider.Readiness) -> String {
        switch readiness {
        case .turnedOff:
            L("Not sent. The on-device model is turned on, but Apple Intelligence is not available on this Mac now. Turn it on in System Settings, or turn the on-device model off in AI settings to use cloud AI.")
        case .unsupported:
            L("Not sent. This Mac cannot run the on-device model. Turn it off in AI settings to use cloud AI.")
        case .notReady, .ready:
            L("Not sent. The on-device model is not ready yet. Try again later, or turn it off in AI settings to use cloud AI.")
        }
    }

    private var onDeviceUnavailableText: String { Self.answer(whileModelIs: onDeviceModelReadiness()) }

    /// What `prepareSend` decided, for `send(_:)` below to carry out.
    public enum PreparedSend {
        case local(AISession.SendLocalAdmission)
        case backend(AISession.SendAdmission)
        /// The message was already appended (both bubbles) because there
        /// was nowhere to route it. `send(_:)` has nothing further to do —
        /// this just lets callers still reach their post-send logic (e.g.
        /// scrolling to the new bubble) the same as any other case.
        case handled
    }

    /// Synchronous half of send(): validates, clears `draft`, and admits the
    /// prompt into `AISession` (`admitSend` for the backend path,
    /// `admitSendLocal` for on-device) — which appends the user's transcript
    /// bubble, and the empty "preparing" assistant bubble, immediately.
    /// Callers must run this directly on the call stack of the user action
    /// (not inside a `Task {}`) so both the composer clearing and the
    /// bubbles show up the instant Enter/Send fires, instead of waiting for
    /// a new Task's turn behind whatever is already queued on the MainActor
    /// (e.g. an in-flight turn's per-token transcript updates) — that
    /// queuing delay is what previously read as "takes forever to send, and
    /// the bubble lags even further behind that". The on-device path used to
    /// skip this (`sendLocal` was a single `async func`), so it alone kept
    /// lagging behind Send whenever the MainActor was busy.
    public func prepareSend() -> PreparedSend? {
        let route = sendRoute
        if case .closed = route { return nil }
        guard let aiSession else { return nil }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        draft = ""
        // A fresh message starts a fresh trust window — "Run All Safe" from
        // an earlier turn must not silently cover statements a later,
 // unrelated request proposes.
        autoApproveSafeThisTurn = false
        // A device with no real license/trial must never reach the metered
        // backend through any branch below — editing included.
        let hasRealLicense: Bool = {
            if case .none = licenseStatus() { return false }
            return true
        }()
 // Editing a past message always goes through the backend
        // versioning/tree state lives in AISession.prepareEdit, which
        // sendLocal's on-device loop doesn't participate in.
        if let messageID = editingMessageID {
            editingMessageID = nil
            guard hasRealLicense else {
                aiSession.admitBlocked(text, reason: LicenseWording.editNeedsCloudAI())
                return .handled
            }
            // With the on-device model preferred, the edited message would go
            // to BerryDB's AI service while the toggle still reads on-device.
            guard route == .backend else {
                aiSession.admitBlocked(text, reason: L(
                    "Editing uses cloud AI. Turn off the on-device model in AI settings to edit this message."
                ))
                return .handled
            }
            guard let admission = aiSession.prepareEdit(messageID: messageID, newText: text) else {
                draft = text
                editingMessageID = messageID
                return nil
            }
            return .backend(admission)
        }
        switch route {
        case .onDevice:
            return .local(aiSession.admitSendLocal(text, provider: makeOnDeviceProvider()))
        case .noCloudAccess:
            // No trial is started here. The email given for Apple
            // Intelligence access is promised to stay on this Mac, and a
            // trial would post it to the license server from a send that
            // never mentioned one. A trial starts only from the License
            // sheet's trial button.
            aiSession.admitBlocked(text, reason: LicenseWording.noCloudAccessInPanel())
            return .handled
        case .onDeviceUnavailable:
            let shown = [text, onDeviceUnavailableText]
            // The text stays in the composer, to be sent once the model runs or
            // cloud AI is chosen. One Return can arrive here twice, from the
            // field and from the button.
            if aiSession.transcript.suffix(2).map(\.text) != shown { aiSession.admitBlocked(text, reason: shown[1]) }
            draft = text
            return .handled
        case .backend:
            return .backend(aiSession.admitSend(text))
        case .closed:
            return nil
        }
    }

    // MARK: - Failed statements

    /// A corrected statement the assistant gave, until the conversation goes
    /// on or the user is done with it.
    struct Fix {
        let query: FailedQuery
        let statement: String
        let droppedComments: Bool
        fileprivate let answerID: UUID
    }

    /// The conversation got a failed statement or a screen without the values,
    /// which the tools that read a tab would give it at the next message.
    private var holdsMaskedQuestion: Bool { transcript.contains { $0.role == .user && AskedQuestion($0.text) != nil } }
    /// The columns of the last question, which `bind` is not told.
    @ObservationIgnored private var askedNames: [String] = []

    private struct TabIsNotRead: LocalizedError {
        let errorDescription: String? =
            "The statements of a tab are not read in a conversation with a question about an error or a screen. The user can run them."
    }

    private var maskLanguage: ValueMask.Language { dataSourceSession == nil ? .sql(session?.config.driver) : .script }

    /// A tool that is given `VALUE_1` would write it into a tab, a file or the
    /// database in the place of the user's value.
    private func refusal(of call: AIToolCall, _ names: [String]) -> String? {
        guard holdsMaskedQuestion,
              call.args.values.contains(where: { ValueMask.hasPlaceholder($0, names: names + askedNames, in: maskLanguage) })
        else { return nil }
        return "Not done: the text has words such as VALUE_1 or NAME_1, which stand for what was left out of this conversation. "
            + "Write the statement in your answer instead. The user puts back what was left out, or Suggest a Fix, below an error, does."
    }

    /// Making one goes through every name, and a list of queries has many
    /// texts, so the last one is kept as it was before it read a text.
    private func newMask(knowing names: [String]) -> ValueMask {
        let language = maskLanguage
        if let lastMask, lastMask.names == names, lastMask.language == language { return lastMask.mask }
        let mask = ValueMask(names: names, language: language)
        lastMask = (names, language, mask)
        return mask
    }
    @ObservationIgnored private var lastMask: (names: [String], language: ValueMask.Language, mask: ValueMask)?

    /// - Parameter ofHistory: The text is one of up to hundreds that ran, so
    ///   nobody wants it corrected, and the tool says the note once for all.
    private func masked(_ text: String, _ names: [String], ofHistory: Bool = false) -> String {
        var mask = newMask(knowing: names + askedNames)
        mask.looksForMisspellings = !ofHistory
        guard text.utf8.count <= FailedQuery.statementLimit, !ValueMask.isAboutSecrets(text), let masked = mask.mask(statement: text) else {
            return "The text is not given in a conversation with a question about an error or a screen."
        }
        guard !ofHistory else { return masked }
        let note = "Values and unknown words are left out here too. The numbers of VALUE_1 and NAME_1 are for this text alone."
        return ([note, masked] + mask.resemblances).joined(separator: "\n\n")
    }

    private var offeredFix: Fix?
    var fix: Fix? { offeredFix.flatMap { $0.answerID == transcript.last?.id ? $0 : nil } }
    /// Puts a fix into its tab. It never runs one.
    @ObservationIgnored var useFix: ((Fix) -> Void)?

    func finishFix(using fix: Fix? = nil) {
        offeredFix = nil
        if let fix { useFix?(fix) }
    }

    /// The answers whose names lead to a screen, by the turn. Gone with the
    /// app: a screen of an earlier day shows something else.
    private var screenLinks: [UUID: ScreenLinks] = [:]
    func links(in answer: UUID) -> ScreenLinks? { screenLinks[answer] }
    @ObservationIgnored var openScreenItem: ((ScreenLinks.Link, ScreenLinks.Origin) -> Void)?

    /// Whether a question can be asked as a message of its own now.
    var canAskAlone: Bool { !isTurnInProgress && !isInteractionPending }

    /// Where a question goes and with whose consent. Taken at the click: the
    /// tables it names are read afterwards, and by then the panel can belong
    /// to another connection.
    struct Destination {
        fileprivate let session: AISession
        fileprivate let conversation: UUID
        fileprivate let route: SendRoute
    }

    /// Nil while the gate is closed: the panel shows why.
    func destination() -> Destination? {
        let route = sendRoute
        guard let aiSession, canAskAlone else { return nil }
        if case .closed = route { return nil }
        return Destination(session: aiSession, conversation: aiSession.threadSwitchID, route: route)
    }

    /// Asks as a message of its own and offers what comes back, if the whole
    /// answer arrives. Sends nothing once `destination` is another one.
    func ask(
        _ kind: ErrorQuestion.Kind, about query: FailedQuery, question: ErrorQuestion, includingValues: Bool, to destination: Destination
    ) async {
        // The values are for this question: what the conversation keeps, and
        // sends along with the next message, has none.
        guard let masked = await question.content(kind),
              let content = includingValues ? await question.content(kind, includingValues: true) : masked
        else { return }
        let line = masked.statement.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        await askAlone(
            content.text, keptAs: masked.text, note: includingValues ? ErrorQuestion.valuesNote : nil,
            title: line.isEmpty ? kind.title : "\(kind.title): \(line)", knowing: question.knownNames, to: destination
        ) { [weak self] answer in
            guard kind == .fix, let statement = content.correction(in: answer.text) else { return }
            self?.offeredFix = Fix(
                query: query, statement: statement, droppedComments: content.droppedComments(in: statement), answerID: answer.id
            )
        }
    }

    /// Asks about a screen. The text is the one Ask shows under What Is Sent,
    /// and the conversation keeps it whole.
    func ask(_ question: ScreenQuestion, _ asked: ScreenQuestion.Asked, to destination: Destination) async {
        let text = question.text(for: asked)
        await askAlone(
            text, keptAs: text, title: "\(asked.title) (\(question.topic))", knowing: question.names, to: destination
        ) { [weak self] answer in
            if !question.links.isEmpty { self?.screenLinks[answer.id] = question.links }
        }
    }

    /// Sends `text` with no tools and nothing of the conversation. Nothing is
    /// sent once `destination` is another one than at the click.
    /// - Parameters:
    ///   - kept: What the conversation keeps, with `note` below it.
    ///   - names: What a masked text of a later tool call keeps as well.
    ///   - finish: Called with an answer that arrived whole.
    private func askAlone(
        _ text: String, keptAs kept: String, note: String? = nil, title: String, knowing names: [String], to destination: Destination,
        finish: @escaping (AITurn) -> Void
    ) async {
        guard let now = self.destination(), now.session === destination.session, now.conversation == destination.conversation,
              now.route == destination.route
        else { return }
        let aiSession = destination.session
        let provider: (any LocalCompletionProvider)?
        switch destination.route {
        case .closed: return
        case .noCloudAccess: return aiSession.admitBlocked(kept, reason: LicenseWording.noCloudAccessInPanel())
        case .onDeviceUnavailable: return aiSession.admitBlocked(kept, reason: onDeviceUnavailableText)
        case .onDevice: provider = makeOnDeviceProvider()
        case .backend: provider = nil
        }
        autoApproveSafeThisTurn = false
        let keptWhole = [kept, note].compactMap(\.self).joined(separator: "\n\n")
        guard let admission = aiSession.admitAlone(text, keptAs: keptWhole, title: title, provider: provider) else { return }
        offeredFix = nil
        askedNames = names
        func run() async {
            if let answer = await aiSession.run(admission) { finish(answer) }
        }
        if provider == nil { await refreshingBalance(of: aiSession, after: run) } else { await run() }
    }

    public func send(_ prepared: PreparedSend) async {
        guard let aiSession else { return }
        switch prepared {
        case .local(let admission):
            await aiSession.runLocal(admission)
        case .backend(let admission):
            await runOnBackendAndRefresh(admission)
        case .handled:
            break
        }
    }

    private func runOnBackendAndRefresh(_ admission: AISession.SendAdmission) async {
        guard let aiSession else { return }
        await refreshingBalance(of: aiSession) { await aiSession.run(admission) }
    }

    private func refreshingBalance(of aiSession: AISession, after turn: () async -> Void) async {
        let completedBefore = completedTurns
        await turn()
        // Reported: an admin's mid-session budget top-up left the quota-
        // exhausted banner (AIPanelView's `balance?.isExhausted` fallback)
        // stuck showing even after a retry succeeded — the 30s throttle
        // below is right for the common case, but must not win when the
        // cache is the one thing actively lying: a turn that just
        // completed without error is direct proof the cached "exhausted"
        // reading is stale, so force the refresh in exactly that case.
        // A completed answer has a refresh of its own, once it is booked.
        if completedTurns == completedBefore {
            let staleExhausted = balance?.isExhausted == true && aiSession.lastError == nil
            await refreshBalance(force: staleExhausted)
        }
 // A fresh chat now exists / got its title on the backend — reflect it.
        await refreshThreads()
    }

 // MARK: - Approval gate backing

    /// Where `bind`'s executor sends a statement that runs without a card:
    /// the workspace's routing, or, until the workspace supplied it, a card
    /// for every engine that has a read-only connection.
    func automaticRunRoute(for session: Session) async -> ReadOnlyRoute {
        guard let readOnlyRoute else { return ReadOnlyRoute.withoutConnections(for: session) }
        return await readOnlyRoute(session)
    }

    /// Whether Run All Safe, used on a card this turn, covers a statement
    /// rated `danger` that the executor proved read-only.
    func trustsSafeStatement(danger: DangerLevel) -> Bool {
        RunAllSafeTrust.skipsCard(danger: danger, readOnly: true, trustedThisTurn: autoApproveSafeThisTurn)
    }

    /// Runs a statement of the assistant's on the bound document, vector or
    /// search connection. `card` is the answer of the statement's approval
    /// card, which the write gate is asked through before a write.
    func runDirectStatement(
        _ sql: String, lease: AIExecutionLease, autoRun: Bool, card: AIApprovalCardPrompter
    ) async -> AIDirectStatementResult {
        guard lease.isValid else { return .denied }
        guard let dataSourceSession else {
            return .payload(["error": "Direct query execution unavailable for this connection"])
        }
        return await AIDataSourceStatement.run(
            sql, on: dataSourceSession, lease: lease, autoRun: autoRun, card: card,
            onRefreshSchema: { Task { @MainActor [weak self] in self?.onRefreshSchema?() } }
        )
    }

    /// What the write gate asks for such a statement, for its card.
    func directStatementDanger(_ sql: String) -> DangerLevel {
        guard let dataSourceSession else { return .safe }
        return AIDataSourceStatement.danger(of: sql, on: dataSourceSession)
    }

    /// A card for `sql`. Run All Safe is not applied here: the executor asks
    /// `trustsSafeStatement` through the gate before it asks for a card, and
    /// a statement it lets through runs on the read-only connection. A card
    /// asked for with `notAutoRunReason` says why that connection could not
    /// take a statement, and must show even under the trust.
    func requestApproval(
        sql: String, danger: DangerLevel, readOnly: Bool = false, timeoutSeconds: TimeInterval = 110,
        notAutoRunReason: ReadOnlyUnavailableReason? = nil, planOnly: Bool = false
    ) async -> Bool {
        await requestCardAnswer(
            sql: sql, danger: danger, readOnly: readOnly, timeoutSeconds: timeoutSeconds,
            notAutoRunReason: notAutoRunReason, planOnly: planOnly
        ) != .declined
    }

    /// A card for a statement the write gate confirms only once a name is
    /// typed. Returns what was typed into the card, or nil when it was
    /// denied, timed out or abandoned by a change of connection.
    func requestTypedApproval(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval = 110) async -> String? {
        let answer = await requestCardAnswer(
            sql: sql, danger: danger, readOnly: false, timeoutSeconds: timeoutSeconds, notAutoRunReason: nil
        )
        guard case .approved(let typed) = answer else { return nil }
        return typed ?? ""
    }

    /// Where a statement that is approved runs.
    var approvalPlace: String? {
        if let session {
            let statements = pendingApproval.map { [$0.sql] } ?? []
            return AlertWritePrompter.location(of: WriteTarget(session: session, running: statements))
        }
        return dataSourceSession.map { AlertWritePrompter.location(of: DataSourceWriteGate.target(for: $0)) }
    }

    /// How many statements `sql` has and what they do, for its card. A text
    /// that cannot be cut into statements counts as one. Of a script for a
    /// document, vector or search store only the changes are counted.
    private func contents(of sql: String) -> (count: Int, operations: [ClassifiedOperation]) {
        if let dataSourceSession {
            return (1, AIDataSourceStatement.operations(of: sql, on: dataSourceSession))
        }
        let driver = session?.config.driver
        let statements = try? StatementSplitter.split(sql, driver: driver, listsRounds: false)
        return (statements?.count ?? 1, DangerGuard.classify(sql, driver: driver))
    }

    private func requestCardAnswer(
        sql: String, danger: DangerLevel, readOnly: Bool, timeoutSeconds: TimeInterval,
        notAutoRunReason: ReadOnlyUnavailableReason?, planOnly: Bool = false
    ) async -> WritePromptAnswer {
        approvalTimeoutTask?.cancel()
        return await withCheckedContinuation { continuation in
            approvalContinuation = continuation
            let contents = contents(of: sql)
            pendingApproval = PendingApproval(
                sql: sql, danger: danger, timeoutSeconds: timeoutSeconds, readOnly: readOnly,
                notAutoRunReason: notAutoRunReason, planOnly: planOnly,
                statementCount: contents.count, operations: contents.operations
            )
            approvalTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(max(0, timeoutSeconds) * 1_000_000_000))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                guard let self, self.pendingApproval != nil else { return }
                self.resolveApproval(false)
            }
        }
    }

    /// `trustRemainingSafeThisTurn`: from the approval card's "Run All Safe"
    /// button, offered only on a statement proven read-only. It approves the
    /// current statement too, not just future ones, and is ignored for a card
    /// that never offered the button. `typed` is the text of the card's
    /// name field, passed on for the write gate to compare.
    public func resolveApproval(_ approved: Bool, trustRemainingSafeThisTurn: Bool = false, typed: String? = nil) {
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil
        let isExpired = pendingApproval?.isExpired ?? false
        if trustRemainingSafeThisTurn, !isExpired, pendingApproval?.offersRunAllSafe == true {
            autoApproveSafeThisTurn = true
        }
        let effectiveApproved = isExpired ? false : approved
        pendingApproval = nil
        approvalContinuation?.resume(returning: effectiveApproved ? .approved(typed: typed) : .declined)
        approvalContinuation = nil
    }

 /// MCP tool approval. A trusted server
    /// auto-approves; otherwise the panel prompts with server/tool/args.
    func requestMCPApproval(serverID: String, toolName: String, argumentsJSON: String, forcePrompt: Bool = false) async -> Bool {
        if trustedMCPServers.contains(serverID), !forcePrompt { return true }
        return await withCheckedContinuation { continuation in
            mcpApprovalContinuation = continuation
            pendingMCPApproval = PendingMCPApproval(serverID: serverID, toolName: toolName, argumentsJSON: argumentsJSON)
        }
    }

    public func resolveMCPApproval(_ approved: Bool, trustServer: Bool = false) {
        if approved, trustServer, let serverID = pendingMCPApproval?.serverID {
            trustedMCPServers.insert(serverID)
            persistSettings()
        }
        pendingMCPApproval = nil
        mcpApprovalContinuation?.resume(returning: approved)
        mcpApprovalContinuation = nil
    }

 // MARK: - Balance

    /// Keeps the balance right for every completed turn of `session`, the
    /// queued and resumed ones included: the turn's own price is taken off at
    /// once, and the server's figures replace it when the turn's stream has
    /// ended. A stopped turn has no price here, only the server's figures.
    func refreshBalance(afterTurnsOf session: AISession) {
        session.onAnswerCompleted = { [weak self] sellMicros in
            guard let self else { return }
            completedTurns += 1
            // Its answer would be from before this turn.
            completedTurnRefresh?.cancel()
            completedTurnRefresh = nil
            if let sellMicros { balance?.charge(sellMicros: sellMicros) }
        }
        session.onCompletedStreamEnded = { [weak self] reachedEnd, sellMicros in
            guard let self else { return }
            // A server that sends no price books the turn before it closes
            // the stream, so there is nothing to wait for.
            let isBooked = reachedEnd && sellMicros == nil
            completedTurnRefresh?.cancel()
            completedTurnRefresh = Task { [weak self, turnBooked] in
                if !isBooked { await turnBooked() }
                guard !Task.isCancelled else { return }
                await self?.refreshBalance(force: true)
            }
        }
        session.onTurnStopped = { [weak self] in self?.turnStopped($0) }
    }

    // MARK: - Stopping a turn

    /// The Stop button: ends the answer now and has the server stop the turn.
    public func stopTurn() {
        aiSession?.stopTurn()
    }

    private func turnStopped(_ turn: AIStoppedTurn) {
        // Nothing waits for the answer to these any more.
        abandonApprovals()
        if !turn.unsentMessages.isEmpty {
            draft = (turn.unsentMessages + [draft]).filter { !$0.isEmpty }.joined(separator: "\n")
        }
        refreshBalance(afterStop: turn)
    }

    /// The server charges what a stopped turn used until then and books it
    /// after the stream is closed. The app closes the stream without waiting
    /// for the event that tells the price.
    private func refreshBalance(afterStop turn: AIStoppedTurn) {
        guard let streamClosed = turn.streamClosed else { return }
        completedTurnRefresh?.cancel()
        completedTurnRefresh = Task { [weak self, turnBooked] in
            await streamClosed.value
            await turnBooked()
            guard !Task.isCancelled else { return }
            await self?.refreshBalance(force: true)
        }
    }

    private func abandonApprovals() {
        approvalTimeoutTask?.cancel()
        approvalTimeoutTask = nil
        approvalContinuation?.resume(returning: .declined)
        approvalContinuation = nil
        pendingApproval = nil
        mcpApprovalContinuation?.resume(returning: false)
        mcpApprovalContinuation = nil
        pendingMCPApproval = nil
    }

    /// Stops the turn that nobody can see any more, and the reading of a
    /// completed turn's stream. The balance is still refreshed.
    func panelClosed() {
        aiSession?.stopTurn()
        aiSession?.stopReadingCompletedStream()
    }

    /// The window closed: nothing it started may go on.
    func workspaceClosed() {
        panelClosed()
        paletteSession?.stopTurn()
    }

    /// Stops the running turns of every window. Returns once the server was
    /// asked to stop them, or did not answer in time.
    public static func stopRunningTurns() async {
        await AISession.stopRunningTurns()
    }

    /// Returns once every finished turn is saved, whichever window it ran in.
    /// The app waits for this before it quits.
    public static func waitForTurnSaves() async {
        await AISession.waitForTurnSaves()
    }

    /// After a sign-out: the usage is that of an account this Mac has left.
    func forgetBalance() {
        balance = nil
        lastQuotaRefreshAttempt = nil
    }

    /// `force` bypasses the throttle: at bind, after a completed turn, and
    /// when the shown "exhausted" state is known to be stale.
    ///
    /// The throttle timestamp is only stamped on a *successful* fetch —
    /// stamping it up front (as this used to) meant a single failed/slow
    /// attempt (e.g. `bind()`'s eager call racing the network right at app
    /// launch) consumed the whole window, silently blocking every refresh
    /// for the next 30s including the one right after the user's first
    /// send — exactly when the balance footer should finally populate.
    public func refreshBalance(force: Bool = false) async {
        if !force, let lastQuotaRefreshAttempt,
           Date().timeIntervalSince(lastQuotaRefreshAttempt) < Self.quotaRefreshInterval {
            return
        }
        guard let backendURL, let token = apiToken() else { return }
        guard let fetched = await fetchBalance(token, backendURL), !Task.isCancelled, apiToken() != nil else { return }
        balance = fetched
        lastQuotaRefreshAttempt = Date()
    }

 /// Global skills directory.
    private static var skillsDirectory: URL {
        DataDirectory.current().appendingPathComponent("skills", isDirectory: true)
    }

 /// Stable per-connection schema hash for the gateway's DDL cache.
    private static func digest(_ objects: [SchemaObject]) -> String {
        let joined = objects
            .map { "\($0.kind.rawValue).\($0.name)" }
            .sorted()
            .joined(separator: ",")
        let hash = SHA256.hash(data: Data(joined.utf8))
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    private static func digestCollections(_ collections: [CollectionRef]) -> String {
        let names = collections.map(\.name).sorted().joined(separator: ",")
        let hash = SHA256.hash(data: Data(names.utf8))
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    /// The `dialect` string sent to `AISession`/the backend system prompt
 /// `.document` reports "mongodb" (the
    /// backend's `system_prompt()` match arm) rather than the generic kind
    /// name; every other kind's `rawValue` already IS its own dialect token
    /// (`"vector"`, `"search"`), so no other special-casing is needed here.
    private static func dialectString(for kind: DataSourceKind) -> String {
        kind == .document ? "mongodb" : kind.rawValue
    }
}

/// Bridges the executor's approval requests to the panel controller without a
/// retain cycle (executor → gate → controller is weak; controller owns both).
/// Internal so tests can put an executor in front of a controller the way
/// `bind` does, without a license token or a network session.
@MainActor
final class ApprovalGateAdapter: AIApprovalGate {
    weak var controller: AIPanelController?

    init(controller: AIPanelController) {
        self.controller = controller
    }

    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool) async -> Bool {
        await controller?.requestApproval(sql: sql, danger: danger, readOnly: autoApprovable) ?? false
    }

    func approve(sql: String, danger: DangerLevel, autoApprovable: Bool, timeoutSeconds: TimeInterval) async -> Bool {
        await controller?.requestApproval(
            sql: sql, danger: danger, readOnly: autoApprovable, timeoutSeconds: timeoutSeconds
        ) ?? false
    }

    func trustsWithoutCard(sql: String, danger: DangerLevel) -> Bool {
        controller?.trustsSafeStatement(danger: danger) ?? false
    }

    /// No Run All Safe on this card (`readOnly: false`): the trust would only
    /// bring the statement back to the same card.
    func approveOnSessionConnection(
        sql: String, danger: DangerLevel, reason: ReadOnlyUnavailableReason, timeoutSeconds: TimeInterval
    ) async -> Bool {
        await controller?.requestApproval(
            sql: sql, danger: danger, readOnly: false, timeoutSeconds: timeoutSeconds, notAutoRunReason: reason
        ) ?? false
    }

    func approvePlanOnly(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> Bool {
        await controller?.requestApproval(sql: sql, danger: danger, timeoutSeconds: timeoutSeconds, planOnly: true) ?? false
    }

    func approveTyped(sql: String, danger: DangerLevel, timeoutSeconds: TimeInterval) async -> String? {
        await controller?.requestTypedApproval(sql: sql, danger: danger, timeoutSeconds: timeoutSeconds)
    }
}

/// Bridges the MCP executor's approval requests to the panel controller.
@MainActor
private final class MCPApprovalAdapter: MCPApprovalGate {
    weak var controller: AIPanelController?

    init(controller: AIPanelController) {
        self.controller = controller
    }

    func approveMCP(serverID: String, toolName: String, argumentsJSON: String, forcePrompt: Bool) async -> Bool {
        await controller?.requestMCPApproval(
            serverID: serverID, toolName: toolName,
            argumentsJSON: argumentsJSON, forcePrompt: forcePrompt
        ) ?? false
    }
}
