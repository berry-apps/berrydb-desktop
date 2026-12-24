import BerryDiagram
import BerryDriverKit
import SwiftUI

/// The diagram of a table: a bar with what can be done with it, the canvas,
/// and a line that says what was read and when.
struct DiagramTabView: View {
    let state: DiagramTabState
    let isProduction: Bool
    /// Nothing tells the app that the tables changed after this.
    let isConnectionLost: Bool
    let onOpen: (DiagramNodeID) -> Void

    @AppStorage("ui.showButtonLabels") private var showButtonLabels = true
    @State private var zoomControls = DiagramZoomControls()

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if let reason = state.reloadFailure {
                noticeRow(DiagramText.notReloaded(reason), interruption: .failed(reason))
                Divider()
            } else if let reading = state.reading,
               let notice = DiagramText.notice(for: reading, of: state.table.name, on: state.driver) {
                noticeRow(notice, interruption: reading.interruption)
                Divider()
            }
            DiagramCanvas(state: state, controls: zoomControls, onOpen: onOpen)
                // Two diagrams of one pane are shown in the same place, and
                // the second would get the canvas of the first with its
                // picture and without the keyboard.
                .id(ObjectIdentifier(state))
            Divider()
            statusBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerBar: some View {
        HStack(spacing: 4) {
            ReloadButton { state.load() }
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .disabled(state.reading == nil || isConnectionLost)
            Menu {
                ForEach(DiagramCopyFormat.allCases, id: \.self) { format in
                    Button(format.title) { state.copy(as: format) }
                }
            } label: {
                Label(L("Copy"), systemImage: "doc.on.doc")
            }
            .menuStyle(.button)
            .buttonStyle(IconButtonStyle(showsLabel: showButtonLabels))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showButtonLabels))
            .fixedSize()
            .disabled(!state.canCopy)
            .help(Text(L("Copy as Picture")) + Text(verbatim: "  ⌘C"))
            Spacer()
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(.bar)
    }

    private func noticeRow(_ text: String, interruption: DiagramReading.Interruption?) -> some View {
        let isWarning = interruption != nil && interruption != .stopped
        return HStack(spacing: 8) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(isWarning ? .orange : .secondary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if interruption != nil {
                Button(L("Try Again")) { state.load() }
                    .disabled(state.isReading)
            }
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: Status

    private var statusBar: some View {
        HStack(spacing: 12) {
            if isProduction { ProductionBadge() }
            if let message = state.message {
                // All of it, in a narrow pane too: nothing else says what a
                // copied text lacks.
                Text(verbatim: message)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                facts
            }
            Spacer(minLength: 0)
            zoomButtons
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.bar)
    }

    @ViewBuilder
    private var facts: some View {
        Text(verbatim: state.database)
            .truncationMode(.middle)
            .help(state.database)
        if state.showsProgress, let progress = state.loader.progress {
            ProgressView().controlSize(.small)
            Text(verbatim: DiagramText.progress(progress, of: state.table.name))
                .monospacedDigit()
            Button { state.loader.stop() } label: { Image(systemName: "stop.fill") }
                .buttonStyle(.plain)
                .help(L("Stop"))
                .accessibilityLabel(L("Stop"))
        } else if let reading = state.reading {
            Text(verbatim: DiagramText.tableCount(of: reading))
                .layoutPriority(1)
            Text(verbatim: DiagramText.readAt(reading.readAt, isConnectionLost: isConnectionLost))
                .foregroundStyle(.secondary)
                .layoutPriority(1)
            if let limit = DiagramText.limit(of: reading, on: state.driver) {
                Label(limit.label, systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .help(limit.explanation)
                    .accessibilityHint(limit.explanation)
            }
        }
    }

    private var zoomButtons: some View {
        HStack(spacing: 6) {
            zoomButton(L("Zoom Out"), "minus.magnifyingglass", "⌘−") { $0.zoomOut() }
            Button { zoomControls.view?.zoomToActualSize() } label: {
                Text(verbatim: "\(Int((zoomControls.zoom * 100).rounded()))%")
                    .monospacedDigit()
                    .frame(minWidth: 34)
            }
            .buttonStyle(.plain)
            .help(Text(L("Actual Size")) + Text(verbatim: "  ⌘0"))
            zoomButton(L("Zoom In"), "plus.magnifyingglass", "⌘+") { $0.zoomIn() }
            zoomButton(L("Zoom to Fit"), "arrow.up.left.and.down.right.magnifyingglass", "⌘9") { $0.zoomToFit() }
        }
        .disabled(state.drawing == nil)
        .fixedSize()
        .layoutPriority(2)
    }

    private func zoomButton(
        _ title: String, _ image: String, _ keys: String, action: @escaping (DiagramScrollView) -> Void
    ) -> some View {
        Button {
            if let view = zoomControls.view { action(view) }
        } label: {
            Image(systemName: image)
        }
        .buttonStyle(.plain)
        .help(Text(verbatim: title + "  " + keys))
        .accessibilityLabel(title)
    }
}
