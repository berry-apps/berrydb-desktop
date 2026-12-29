import BerryCore
import Observation
import SwiftUI

/// What a window says about actions that wait for the session's connection.
@MainActor
@Observable
final class ConnectionWait {
    /// Nil while nothing waits, and for the first moment of a wait: most end
    /// at once, and a notice that comes and goes with each would flicker.
    private(set) var shown: SessionGate.Waiting?
    @ObservationIgnored private var showing: Task<Void, Never>?

    /// Follows `gate` until the caller is cancelled or the session closes.
    func follow(_ gate: SessionGate?, delay: Duration = .milliseconds(500)) async {
        hide()
        guard let gate else { return }
        for await waiting in gate.waitingChanges() {
            if waiting == nil {
                hide()
            } else if shown != nil {
                shown = waiting
            } else if showing == nil {
                showing = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    self?.showing = nil
                    self?.shown = gate.waiting
                }
            }
        }
        hide()
    }

    private func hide() {
        showing?.cancel()
        showing = nil
        shown = nil
    }
}

/// Says why an action has not started yet and offers to give it up. Without
/// it a grid or a designer would seem to hang for as long as an import runs.
private struct ConnectionWaitBanner: ViewModifier {
    let session: Session?
    @State private var wait = ConnectionWait()

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let waiting = wait.shown, let session {
                    banner(waiting, session: session)
                }
            }
            .task(id: session?.id) { await wait.follow(session?.gate) }
    }

    private func banner(_ waiting: SessionGate.Waiting, session: Session) -> some View {
        WaitNotice(text: connectionWaitText(waiting)) { session.gate.stopWaiting() }
    }
}

/// Says that closing or disconnecting waits until a text is saved. Without it
/// Save would seem to do nothing for as long as that takes.
private struct SaveWaitBanner: ViewModifier {
    let viewModel: WorkspaceViewModel
    /// Set after a moment, as in `ConnectionWait`.
    @State private var shown: UUID?

    func body(content: Content) -> some View {
        let waiting = viewModel.waitingStep?.id
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if let waiting, waiting == shown {
                    WaitNotice(text: L("Waiting until the text is saved.")) { viewModel.stopWaitingForSave() }
                }
            }
            .task(id: waiting) {
                try? await Task.sleep(for: .milliseconds(500))
                if !Task.isCancelled { shown = waiting }
            }
    }
}

private struct WaitNotice: View {
    let text: String
    let stop: () -> Void

    var body: some View {
        WindowNotice(text: text) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
        } action: {
            Button(L("Stop Waiting"), action: stop)
                .help(L("What is waiting is not run. What is running goes on."))
        }
    }
}

/// A line across the top of a window's content: what is the case, and the one
/// thing to do about it.
struct WindowNotice<Mark: View, Action: View>: View {
    let text: String
    @ViewBuilder var mark: () -> Mark
    @ViewBuilder var action: () -> Action

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                mark()
                Text(verbatim: text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                action()
            }
            .font(.caption)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.bar)
            Divider()
        }
    }
}

/// Names what has to end first, and how much waits for it when that is more
/// than one action, since Stop Waiting gives all of them up.
func connectionWaitText(_ waiting: SessionGate.Waiting, bundle: Bundle = berryModuleBundle) -> String {
    let reason = switch waiting.blocker {
    case .statement: String(localized: "Waiting for the statement that is running on this connection.", bundle: bundle)
    case .edits: String(localized: "Waiting until the edits being saved on this connection are done.", bundle: bundle)
    case .schemaChange: String(localized: "Waiting for a schema change on this connection.", bundle: bundle)
    case .drop: String(localized: "Waiting for a drop on this connection.", bundle: bundle)
    case .csvImport: String(localized: "Waiting for the CSV import on this connection.", bundle: bundle)
    case .script: String(localized: "Waiting for the SQL import on this connection.", bundle: bundle)
    case .explain: String(localized: "Waiting for a query plan on this connection.", bundle: bundle)
    case .transactionControl:
        String(localized: "Waiting until the transaction on this connection has begun or ended.", bundle: bundle)
    }
    guard waiting.count > 1 else { return reason }
    return reason + " " + String(localized: "Actions waiting: \(waiting.count)", bundle: bundle)
}

extension View {
    /// Shows what waits for `session`'s connection. One for each window, and
    /// for each sheet that starts work there: it covers the window's own.
    func connectionWaitBanner(_ session: Session?) -> some View {
        modifier(ConnectionWaitBanner(session: session))
    }

    /// Shows that a step of `viewModel` waits for a save. One for each window.
    func saveWaitBanner(_ viewModel: WorkspaceViewModel) -> some View {
        modifier(SaveWaitBanner(viewModel: viewModel))
    }
}
