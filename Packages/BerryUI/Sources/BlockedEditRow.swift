import SwiftUI

/// An edit that the engine cannot make, with the way to take it back. The
/// button goes below a sentence that needs more than one line: beside it, in
/// a narrow list, it left the text a few words a line.
struct BlockedEditRow: View {
    let message: String
    let onUndo: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                reason
                Spacer(minLength: 4)
                button
            }
            VStack(alignment: .leading, spacing: 4) {
                reason.fixedSize(horizontal: false, vertical: true)
                button.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.caption)
    }

    private var reason: some View {
        Label(message, systemImage: "nosign").foregroundStyle(.red)
    }

    private var button: some View {
        Button(L("Undo This Edit"), action: onUndo).controlSize(.small)
    }
}
