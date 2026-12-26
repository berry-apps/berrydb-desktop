import BerryCore
import SwiftUI

/// How a statement stands. Each state has a shape of its own besides its
/// color, for whoever cannot tell the colors apart.
enum StatusMark: CaseIterable {
    case running, succeeded, stopped, uncertain, failed

    init(_ status: ExecutedStatement.Status?) {
        self = switch status {
        case .success: .succeeded
        case .cancelled, .notCarriedOut: .stopped
        case .unconfirmed: .uncertain
        case .failed, nil: .failed
        }
    }

    @MainActor
    init(_ buffer: ResultBuffer) {
        self = switch buffer.state {
        case .running: .running
        case .complete: .succeeded
        case .cancelled: buffer.cancellation == .unconfirmed ? .uncertain : .stopped
        case .failed: .failed
        }
    }

    var symbolName: String {
        switch self {
        case .running: "ellipsis.circle"
        case .succeeded: "checkmark.circle.fill"
        case .stopped: "stop.circle"
        case .uncertain: "questionmark.diamond.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    var label: String {
        switch self {
        case .running: L("Running")
        case .succeeded: L("Succeeded")
        case .stopped: L("Stopped")
        case .uncertain: L("Outcome unknown")
        case .failed: L("Failed")
        }
    }

    /// The system's green and orange have a contrast of about 2 to 1 with
    /// white. These have at least 4.5 to 1 with the window's backgrounds, which
    /// text in them needs (https://www.w3.org/TR/WCAG22/#contrast-minimum).
    var shades: (light: Int, dark: Int) {
        switch self {
        case .running: (0x0A5CBF, 0x72BAFF)
        case .succeeded: (0x1B6E2C, 0x45D163)
        case .stopped, .uncertain: (0x8F3F00, 0xFFAE52)
        case .failed: (0xB3261E, 0xFF9A94)
        }
    }

    var color: Color { Color(nsColor: EditorColors.text(light: shades.light, dark: shades.dark)) }
}

struct StatusSymbol: View {
    let mark: StatusMark

    var body: some View {
        Image(systemName: mark.symbolName)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(mark.color)
            .frame(width: 13)
            .accessibilityLabel(mark.label)
    }
}
