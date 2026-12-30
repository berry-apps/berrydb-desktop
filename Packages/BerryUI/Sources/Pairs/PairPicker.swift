import BerryGraph
import BerryStore
import SwiftUI

/// Chooses the two connections of a pair, one below the other where the pane
/// is too narrow for both.
public struct PairPicker<Action: View>: View {
    private let choice: PairChoice
    private let isRunning: Bool
    private let action: Action

    /// - Parameter action: the button after the two, which stays usable while
    ///   the comparison runs.
    public init(_ choice: PairChoice, isRunning: Bool, @ViewBuilder action: () -> Action) {
        self.choice = choice
        self.isRunning = isRunning
        self.action = action()
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: BerryTheme.Space.md) {
                source.frame(maxWidth: 320, alignment: .leading)
                swap
                target.frame(maxWidth: 320, alignment: .leading)
                action
            }
            .fitsFrom(width: 588)
            VStack(spacing: BerryTheme.Space.sm) {
                HStack(spacing: BerryTheme.Space.md) {
                    source.frame(maxWidth: .infinity, alignment: .leading)
                    swap
                }
                HStack(spacing: BerryTheme.Space.md) {
                    target.frame(maxWidth: .infinity, alignment: .leading)
                    action
                }
            }
        }
    }

    private var source: some View {
        side(.source, L("Source"), Binding(get: { choice.source }, set: { choice.source = $0 }))
    }

    private var target: some View {
        side(.target, L("Target"), Binding(get: { choice.target }, set: { choice.target = $0 }))
    }

    private var swap: some View { SwapSidesButton { choice.swap() }.disabled(isRunning) }

    private func side(_ side: SchemaComparison.Side, _ title: String, _ selection: Binding<UUID?>) -> some View {
        let connections = choice.connections(on: side)
        let chosen = connections.first { $0.id == selection.wrappedValue }
        return HStack(spacing: BerryTheme.Space.xs) {
            ConnectionPicker(title: title, connections: connections, label: choice.label(of:), selection: selection)
            if let chosen, chosen.isProduction { ProductionBadge() }
        }
        .disabled(isRunning)
    }
}

extension PairPicker where Action == EmptyView {
    /// Without a button after the two.
    public init(_ choice: PairChoice, isRunning: Bool) {
        self.init(choice, isRunning: isRunning) { EmptyView() }
    }
}

/// Chooses one saved connection, or none.
struct ConnectionPicker: View {
    let title: String
    let connections: [ConnectionProfile]
    let label: @MainActor (ConnectionProfile) -> String
    @Binding var selection: UUID?

    var body: some View {
        Picker(title, selection: $selection) {
            Text(L("Choose a connection")).tag(UUID?.none)
            ForEach(connections) { profile in Text(label(profile)).tag(UUID?.some(profile.id)) }
        }
    }
}

struct SwapSidesButton: View {
    let swap: () -> Void

    var body: some View {
        Button { swap() } label: { Image(systemName: "arrow.left.arrow.right") }
            .help(L("Swap Source and Target"))
            .accessibilityLabel(L("Swap Source and Target"))
    }
}
