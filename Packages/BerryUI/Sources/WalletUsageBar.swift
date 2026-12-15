import SwiftUI

/// One wallet of `AIPanelController.Balance.wallets` as a bar split into one
/// segment per model (the largest few, then one for the rest), then a grey
/// segment for usage recorded before the server tracked it per model. The
/// dot before the figures carries the server's `level`; the segments carry
/// the models, so the two colour meanings never share a hue. An expired
/// wallet is drawn grey and dimmed instead: its `exhausted` level describes
/// a trial that has ended, not a limit the account is hitting.
struct WalletUsageBar: View {
    typealias Wallet = AIPanelController.Balance.Wallet

    let wallet: Wallet
    /// Lists each model with its value under the bar, the expiry and full
    /// figures in the header. Without it, the header fits one line of the
    /// AI panel at its 300pt minimum width: no expiry, compact token
    /// figures, and the details in the tooltip instead.
    var showsLegend = false
    /// Shows "Used up" in place of figures once `used` reaches `limit`. The
    /// server charges a turn after admitting it, so an overdrawn wallet reads
    /// as a ratio above 100% ("4.4K/1K used"); the true figures stay in the
    /// tooltip. The License sheet leaves this off and keeps its figures.
    var capsOverflow = false

    /// Segment colours by model position. Green, mint, yellow, orange, red
    /// and pink are left out because they read as a `level` (pink renders
    /// close to the exhausted red), and grey marks untracked usage.
    nonisolated static let modelPalette: [Color] = [.blue, .purple, .teal, .indigo, .cyan, .brown]

    nonisolated static func color(for level: Wallet.Level) -> Color {
        switch level {
        case .ok: .green
        case .warning: .yellow
        case .exhausted: .red
        }
    }

    nonisolated static func indicatorColor(of wallet: Wallet, now: Date = Date()) -> Color {
        wallet.isExpired(now: now) ? .gray : color(for: wallet.level)
    }

    nonisolated static func isDimmed(_ wallet: Wallet, now: Date = Date()) -> Bool {
        wallet.isExpired(now: now)
    }

    /// Colour of `wallet.segments[index]`.
    nonisolated static func segmentColor(at index: Int, of wallet: Wallet) -> Color {
        let segments = wallet.segments
        guard segments.indices.contains(index), segments[index].source != .untracked else { return .gray }
        return modelPalette[index % modelPalette.count]
    }

    /// The paid title names spending, not the balance, because the AI panel
    /// footer shows the remaining balance as "credit" right below it.
    nonisolated static func title(of wallet: Wallet) -> String {
        switch wallet.kind {
        case .trial: L("Free trial")
        case .paid: L("Credit used")
        }
    }

    nonisolated static func levelDescription(_ level: Wallet.Level) -> String {
        switch level {
        case .ok: L("Usage level OK")
        case .warning: L("Running low")
        case .exhausted: L("Used up")
        }
    }

    /// Tokens with grouping separators; micro-USD as dollars to the cent.
    nonisolated static func formatted(_ value: Int, in unit: Wallet.Unit) -> String {
        switch unit {
        case .tokens: value.formatted(.number)
        case .microUSD: "$" + String(format: "%.2f", Double(value) / 1_000_000)
        }
    }

    /// `compact` abbreviates token figures with the locale's compact
    /// notation ("850K/1M used"); full seven-digit figures wrap the AI
    /// panel footer onto two lines. Dollar figures are short already.
    nonisolated static func usageSummary(of wallet: Wallet, compact: Bool = false) -> String {
        switch (wallet.unit, compact) {
        case (.tokens, true):
            let used = wallet.used.formatted(.number.notation(.compactName))
            let limit = wallet.limit.formatted(.number.notation(.compactName))
            return L("\(used)/\(limit) used")
        case (.tokens, false):
            return L("\(formatted(wallet.used, in: .tokens))/\(formatted(wallet.limit, in: .tokens)) tokens used")
        case (.microUSD, _):
            return L("\(formatted(wallet.used, in: .microUSD)) of \(formatted(wallet.limit, in: .microUSD)) used")
        }
    }

    nonisolated static func isOverdrawn(_ wallet: Wallet) -> Bool {
        wallet.limit > 0 && wallet.used >= wallet.limit
    }

    nonisolated static func headerSummary(of wallet: Wallet, compact: Bool, capsOverflow: Bool) -> String {
        capsOverflow && isOverdrawn(wallet) ? levelDescription(.exhausted) : usageSummary(of: wallet, compact: compact)
    }

    /// Full figures, the expiry if any, then the legend rows, so the
    /// compact footer loses no detail.
    nonisolated static func tooltip(of wallet: Wallet, now: Date = Date()) -> String {
        let header = [usageSummary(of: wallet)] + (wallet.expiresAt.map { [expiryText($0, now: now)] } ?? [])
        let rows = legendEntries(of: wallet).map { "\($0.label): \($0.value)" }
        return ([header.joined(separator: " · ")] + rows).joined(separator: "\n")
    }

    /// Label and value per segment, in segment order. An empty untracked
    /// segment has no row; it is last, so the rows' indices still match
    /// `segmentColor(at:of:)`.
    nonisolated static func legendEntries(of wallet: Wallet) -> [(label: String, value: String)] {
        wallet.segments.compactMap { segment in
            let label: String
            switch segment.source {
            case .model(let model): label = "\(model.name) (\(model.providerName))"
            case .otherModels: label = L("Other models")
            case .untracked:
                guard segment.value > 0 else { return nil }
                label = L("Earlier usage")
            }
            return (label: label, value: formatted(segment.value, in: wallet.unit))
        }
    }

    /// "Expired" once the date has passed, since "Expires" with a past date
    /// reads as a mistake.
    nonisolated static func expiryText(_ date: Date, now: Date = Date()) -> String {
        let day = date.formatted(date: .abbreviated, time: .omitted)
        return Wallet.isExpired(date, now: now) ? L("Expired \(day)") : L("Expires \(day)")
    }

    /// An expired wallet's status is its expiry, not "Used up".
    nonisolated static func accessibilityValue(of wallet: Wallet, now: Date = Date()) -> String {
        let status = if let expiresAt = wallet.expiresAt, wallet.isExpired(now: now) {
            expiryText(expiresAt, now: now)
        } else {
            levelDescription(wallet.level)
        }
        return [usageSummary(of: wallet), status].joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            summary
            if showsLegend {
                legend
            }
        }
        .help(Self.tooltip(of: wallet))
    }

    /// The header and bar read as one accessibility element; the legend rows
    /// stay separate so each model's figure is reachable.
    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle()
                    .fill(Self.indicatorColor(of: wallet))
                    .frame(width: 6, height: 6)
                Text(Self.title(of: wallet)).fontWeight(.medium)
                Spacer()
                if showsLegend, let expiresAt = wallet.expiresAt {
                    Text(Self.expiryText(expiresAt))
                        .foregroundStyle(.secondary)
                }
                Text(Self.headerSummary(of: wallet, compact: !showsLegend, capsOverflow: capsOverflow))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.caption2)
            .lineLimit(showsLegend ? nil : 1)
            bar
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.title(of: wallet))
        .accessibilityValue(Self.accessibilityValue(of: wallet))
    }

    private var bar: some View {
        let fractions = Wallet.segmentFractions(of: wallet)
        return GeometryReader { proxy in
            HStack(spacing: 0) {
                ForEach(fractions.indices, id: \.self) { index in
                    Rectangle()
                        .fill(Self.segmentColor(at: index, of: wallet))
                        .frame(width: proxy.size.width * fractions[index])
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.2))
            .clipShape(Capsule())
        }
        .frame(height: 6)
        .opacity(Self.isDimmed(wallet) ? 0.4 : 1)
    }

    private var legend: some View {
        let entries = Self.legendEntries(of: wallet)
        return VStack(alignment: .leading, spacing: 1) {
            ForEach(entries.indices, id: \.self) { index in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Self.segmentColor(at: index, of: wallet))
                        .frame(width: 8, height: 8)
                    Text(entries[index].label)
                    Spacer()
                    Text(entries[index].value).monospacedDigit()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
    }
}
