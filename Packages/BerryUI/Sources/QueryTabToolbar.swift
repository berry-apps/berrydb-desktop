import SwiftUI

/// Shared "new query tab" toolbar shell (#2): the Run/
/// Stop button pattern, spacing, padding, and background are identical
/// across every connection type's query tab (SQL/Mongo/Qdrant) — only the
/// connection-type-specific extras (Explain/Format for SQL, mode picker/Save
/// for Qdrant) differ, injected via `leading`/`trailing`. That split mirrors
/// what was actually asked: one shared component for opening/running a new
/// query tab, with per-connection-type logic staying separate.
struct QueryTabToolbar<Leading: View, Trailing: View>: View {
    let canRun: Bool
    let isRunning: Bool
    let onRun: () -> Void
    let onStop: () -> Void
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = false

    init(
        canRun: Bool,
        isRunning: Bool,
        onRun: @escaping () -> Void,
        onStop: @escaping () -> Void,
        @ViewBuilder leading: @escaping () -> Leading = { EmptyView() },
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.canRun = canRun
        self.isRunning = isRunning
        self.onRun = onRun
        self.onStop = onStop
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        WrappingBar {
            HStack(spacing: 3) { execution }
            trailing()
            WindowEnvironmentBadge()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.bar)
    }

    @ViewBuilder
    private var execution: some View {
        Button(action: onRun) {
            Label(L("Run"), systemImage: "play.fill")
        }
        .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
        .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
        .disabled(!canRun)
        .help(Text(L("Run")) + Text(verbatim: "  ⌘R"))

        if isRunning {
            ProgressView().controlSize(.small)
            Button(action: onStop) {
                Label(L("Stop"), systemImage: "stop.fill")
            }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .help(L("Stop"))
        }

        leading()
    }
}

/// The first view at the left and the others at the right, on further lines
/// where the pane is too narrow for all of them in one. An `HStack` would
/// break the words of the buttons instead.
struct WrappingBar: Layout {
    var spacing: CGFloat = 3
    /// Puts all but the last view at the left, one after another.
    var startsAtLeading = false

    private struct Line {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat { items.map(\.size.height).max() ?? 0 }
    }

    private func lines(of subviews: Subviews, in width: CGFloat) -> [Line] {
        var lines = [Line()]
        for index in subviews.indices {
            var size = subviews[index].sizeThatFits(.unspecified)
            if size.width > width { size = subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            let isFirst = lines[lines.count - 1].items.isEmpty
            if !isFirst, lines[lines.count - 1].width + spacing + size.width > width { lines.append(Line()) }
            let gap = lines[lines.count - 1].items.isEmpty ? 0 : spacing
            lines[lines.count - 1].items.append((index, size))
            lines[lines.count - 1].width += gap + size.width
        }
        return lines
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let wrapped = lines(of: subviews, in: proposal.width ?? .infinity)
        let gaps = spacing * CGFloat(wrapped.count - 1)
        let height: CGFloat = wrapped.reduce(gaps) { $0 + $1.height }
        return CGSize(width: proposal.width ?? wrapped[0].width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var top = bounds.minY
        for line in lines(of: subviews, in: bounds.width) {
            if startsAtLeading {
                var left = bounds.minX
                for (index, size) in line.items {
                    let isLast = index == subviews.endIndex - 1
                    let point = CGPoint(x: isLast ? bounds.maxX - size.width : left, y: top + line.height / 2)
                    subviews[index].place(at: point, anchor: .leading, proposal: ProposedViewSize(size))
                    left += size.width + spacing
                }
                top += line.height + spacing
                continue
            }
            var right = bounds.maxX
            for (index, size) in line.items.reversed() {
                let x = index == subviews.startIndex ? bounds.minX : right - size.width
                let point = CGPoint(x: x, y: top + line.height / 2)
                subviews[index].place(at: point, anchor: .leading, proposal: ProposedViewSize(size))
                right -= size.width + spacing
            }
            top += line.height + spacing
        }
    }
}
