import BerryDriverKit
import SwiftUI

extension EnvironmentValues {
    /// The environment label of the connection a window works on.
    @Entry var connectionEnvironment: EnvironmentLabel?
}

extension EnvironmentLabel {
    var title: String {
        switch self {
        case .development: L("Development")
        case .staging: L("Staging")
        case .production: L("Production")
        case .custom(let name, _): name
        }
    }

    /// The title where the connection's name stands beside it and needs the
    /// room more.
    var shortTitle: String {
        let longest = 14
        return title.count > longest ? title.prefix(longest - 1).trimmingCharacters(in: .whitespaces) + "…" : title
    }

    /// Red, green and blue of the fill. White text on each has a contrast of
    /// at least 4.5 to 1, the minimum WCAG 2.2 sets for small text
    /// (https://www.w3.org/TR/WCAG22/#contrast-minimum), whatever the window
    /// behind it looks like.
    var fill: (red: Double, green: Double, blue: Double) {
        switch self {
        case .production: (0.75, 0.13, 0.11)
        case .staging: (0.68, 0.30, 0.02)
        case .development: (0.08, 0.46, 0.22)
        case .custom(_, let color):
            switch color {
            case .blue: (0.11, 0.31, 0.80)
            case .teal: (0.04, 0.44, 0.44)
            case .purple: (0.46, 0.17, 0.74)
            case .pink: (0.72, 0.10, 0.40)
            case .brown: (0.45, 0.29, 0.17)
            case .gray: (0.32, 0.35, 0.40)
            }
        }
    }

    var fillColor: SwiftUI.Color { SwiftUI.Color(.sRGB, red: fill.red, green: fill.green, blue: fill.blue) }
}

extension EnvironmentLabel.Color {
    var title: String {
        switch self {
        case .blue: L("Blue")
        case .teal: L("Teal")
        case .purple: L("Purple")
        case .pink: L("Pink")
        case .brown: L("Brown")
        case .gray: L("Gray")
        }
    }
}

/// The name of an environment on its colour. The name is always there, since
/// a colour alone says nothing in greyscale or to VoiceOver.
struct EnvironmentBadge: View {
    let label: EnvironmentLabel
    /// Read out with the label where the badge is the only place that names
    /// the connection.
    var connectionName: String?
    /// Where nothing beside the badge needs the room.
    var isWhole = false
    @Environment(\.colorSchemeContrast) private var contrast

    var text: String { isWhole ? label.title : label.shortTitle }

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(label.fillColor, in: RoundedRectangle(cornerRadius: 3))
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 3).stroke(Color.primary, lineWidth: 1)
                }
            }
            .foregroundStyle(.white)
            .help(label.title)
            .accessibilityLabel(connectionName.map { "\($0), \(label.title)" } ?? label.title)
    }
}

/// The badge of the window's connection and whether it is read-only, nothing
/// for one that is neither labelled nor read-only.
struct WindowEnvironmentBadge: View {
    var connectionName: String?
    @Environment(\.connectionEnvironment) private var label
    @Environment(\.isReadOnlyConnection) private var isReadOnly

    var body: some View {
        if let label { EnvironmentBadge(label: label, connectionName: connectionName) }
        if isReadOnly { ReadOnlyBadge() }
    }
}

/// The badge where only production is marked.
struct ProductionBadge: View {
    var body: some View { EnvironmentBadge(label: .production) }
}
