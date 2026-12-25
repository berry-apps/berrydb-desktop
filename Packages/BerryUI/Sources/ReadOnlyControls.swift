import SwiftUI

extension EnvironmentValues {
    /// The connection a window works on is in read-only mode.
    @Entry var isReadOnlyConnection = false
}

extension View {
    /// For a control that starts a write: inactive on a read-only connection,
    /// with the reason in its tooltip.
    func startsWrite() -> some View { modifier(WriteControl()) }
}

private struct WriteControl: ViewModifier {
    @Environment(\.isReadOnlyConnection) private var isReadOnly

    func body(content: Content) -> some View {
        if isReadOnly {
            content.disabled(true).help(ReadOnlyText.reason)
        } else {
            content
        }
    }
}

enum ReadOnlyText {
    static var reason: String { L("This connection is read-only, so nothing can be changed here.") }
}

/// Says in words that the window's connection is in read-only mode.
struct ReadOnlyBadge: View {
    var body: some View {
        Label(L("Read-only"), systemImage: "lock.fill")
            .font(.system(size: 10, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay { RoundedRectangle(cornerRadius: 3).stroke(Color.secondary, lineWidth: 1) }
            .help(ReadOnlyText.reason)
    }
}

/// The reason as a line of a menu, where a tooltip would not be seen.
struct ReadOnlyMenuNote: View {
    @Environment(\.isReadOnlyConnection) private var isReadOnly

    var body: some View {
        if isReadOnly { Text(ReadOnlyText.reason) }
    }
}
