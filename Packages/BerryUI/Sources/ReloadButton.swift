import SwiftUI

extension EnvironmentValues {
    /// Whether the pane of a view is the one a person works in. True without
    /// a second pane.
    @Entry var isInFocusedPane = true
}

/// Reads what a tab shows again, also with ⌘R. The keys work only in the
/// focused pane: SwiftUI asks every button of the window before the view with
/// the keyboard and before the menu, so a table beside an editor would take
/// them from Run.
struct ReloadButton: View {
    let action: () -> Void
    @Environment(\.isInFocusedPane) private var isInFocusedPane

    var body: some View {
        Button(action: action) { Label(L("Reload"), systemImage: "arrow.clockwise") }
            .keyboardShortcut(isInFocusedPane ? KeyboardShortcut("r", modifiers: .command) : nil)
            .help(Text(L("Reload")) + Text(verbatim: "  ⌘R"))
    }
}
