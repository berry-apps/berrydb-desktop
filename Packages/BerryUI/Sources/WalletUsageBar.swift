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
    /// Lists each model with its value under the bar. The AI panel footer
    /// has no room for it and shows the same list as a tooltip instead.
    var showsLegend = false

    /// Segment colours by model position. Green, yellow, orange and red are
    /// left out because they would read as a `level`.
    nonisolated static let modelPalette: [Color] = [.blue, .purple, .teal, .pink, .indigo, .cyan, .brown]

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

    nonisolated static func usageSummary(of wallet: Wallet) -> String {
        let used = formatted(wallet.used, in: wallet.unit)
        let limit = formatted(wallet.limit, in: wallet.unit)
        switch wallet.unit {
        case .tokens: return L("\(used)/\(limit) tokens used")
        case .microUSD: return L("\(used) of \(limit) used")
        }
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
        .help(Self.legendEntries(of: wallet).map { "\($0.label): \($0.value)" }.joined(separator: "\n"))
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
                if let expiresAt = wallet.expiresAt {
                    Text(Self.expiryText(expiresAt))
                        .foregroundStyle(.secondary)
                }
                Text(Self.usageSummary(of: wallet))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .font(.caption2)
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
