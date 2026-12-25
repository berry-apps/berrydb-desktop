import BerryCore
import BerryDriverKit
import SwiftUI

/// Everything the server said about the selected session, and what can be
/// done to it.
struct SessionDetailView: View {
    let model: ProcessListModel
    let entry: SessionEntry

    private var session: SessionSnapshot { entry.session }
    private var isEnded: Bool { model.ended != nil }
    private var status: SessionActionProgress? { isEnded ? .ended : model.progress[session.key] }

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
            header
            if let progress = session.progress, !isEnded { bar(progress) }
            ScrollView {
                VStack(alignment: .leading, spacing: BerryTheme.Space.sm) {
                    facts
                    statement
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(BerryTheme.Space.md)
        .background(BerryTheme.panel)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Details of session \(session.id.text)"))
    }

    private var header: some View {
        WrappingBar(spacing: BerryTheme.Space.sm) {
            title.fixedSize()
            if let privilege = session.missingPrivilege, ProcessListText.canAct(on: session), !isEnded {
                Text(ProcessListText.missing(privilege)).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let grant = model.grantStatement(for: privilege) {
                    CopyTextButton(title: L("Copy Statement for the Administrator"), text: grant)
                }
            } else if !isEnded, ProcessListText.canAct(on: session) {
                if model.activity?.cancel != nil { button(.cancelStatement) }
                button(.endSession)
            }
        }
    }

    private var title: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            let look = ProcessListText.look(of: session.state)
            Label {
                Text(status.map(ProcessListText.label(for:)) ?? SessionColumn.state.text(of: entry)).font(.headline)
            } icon: {
                Image(systemName: status.map(ProcessListText.symbol(of:)) ?? look.symbol)
                    .foregroundStyle(status == nil ? Color(nsColor: look.color) : .secondary)
            }
            Text(L("Session \(session.id.text)")).foregroundStyle(.secondary)
            if status == .sending { ProgressView().controlSize(.small) }
        }
    }

    private func button(_ action: SessionAction) -> some View {
        Button(ProcessListText.title(of: action), role: action == .endSession ? .destructive : nil) {
            Task { await model.send(action, to: session) }
        }
        .disabled(!model.canSend(action, to: session))
    }

    private func bar(_ progress: ActivityProgress) -> some View {
        ProgressView(value: progress.fraction) {
            Text([progress.step, progress.fraction.formatted(.percent.precision(.fractionLength(0)))]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var facts: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .topLeading)], alignment: .leading, spacing: 6) {
            ForEach(ProcessListText.facts(of: entry), id: \.label) { fact in
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.label).font(.caption).foregroundStyle(.secondary)
                    Text(fact.value).font(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    @ViewBuilder
    private var statement: some View {
        if !entry.statement.isEmpty {
            HStack {
                Text(entry.runningFor == nil ? L("Last statement") : L("Statement")).font(.caption).foregroundStyle(.secondary)
                CopyTextButton(title: L("Copy"), text: entry.statement).buttonStyle(.borderless).controlSize(.small)
            }
            Text(entry.statement)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
