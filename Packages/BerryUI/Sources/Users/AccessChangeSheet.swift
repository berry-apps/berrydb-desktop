import BerryCore
import BerryDriverKit
import SwiftUI

/// Chooses what an account may do in a database or a schema and shows the
/// statements for it with what they lead to.
struct AccessChangeSheet: View {
    let session: Session?
    let model: AccessChangeModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "lock.open").accessibilityHidden(true)
                Text(L("Change the Access of “\(model.accountText)”")).font(.headline).lineLimit(1).truncationMode(.middle)
            }
            .padding(10)
            Divider()
            content
            Divider()
            footer
        }
        .connectionWaitBanner(session)
        .frame(width: 560)
        .frame(minHeight: 300, maxHeight: 700)
        .task { await model.prepare() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .reading:
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                report
                AccessNote(text: message, symbol: "xmark.octagon.fill", color: .red)
            }
            .padding(16).frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        case .ready:
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    report
                    if let planner = model.planner { choices(planner) }
                    if let change = model.change, let planner = model.planner {
                        section(L("Now"), AccessChangeText.state(change.before))
                        section(L("With this change"), AccessChangeText.effects(
                            change, scope: planner.scope, concernsReader: planner.concernsReader
                        ))
                        if change.canApply { StatementPreview(statements: change.statements) }
                    } else {
                        Text(L("There is no database or schema to choose.")).foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .disabled(model.isApplying)
            }
        }
    }

    @ViewBuilder
    private var report: some View {
        if let report = model.report {
            VStack(alignment: .leading, spacing: 4) {
                switch report {
                case .done: AccessNote(text: L("The change was made."), symbol: "checkmark.circle", color: .green)
                case .differs(let difference):
                    ForEach(AccessChangeText.difference(difference), id: \.self) { line in
                        AccessNote(text: line.text, symbol: line.symbol, color: line.color)
                    }
                case .failed(let reason):
                    AccessNote(text: reason, symbol: "xmark.octagon.fill", color: .red).textSelection(.enabled)
                }
                // Not where the reading failed, which is then said instead.
                if model.planner != nil {
                    AccessNote(text: L("“Now” was read after that and shows what took effect."), symbol: "info.circle", color: .secondary)
                }
            }
        }
    }

    private func choices(_ planner: AccessChangePlanner) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(L("Where"), selection: Binding { model.place } set: { model.choose($0) }) {
                ForEach(planner.places, id: \.self) { place in
                    Text(verbatim: "\(UserAccessText.level(place.level)): \(UserAccessText.name(place))").tag(Optional(place))
                }
            }
            Picker(L("Access"), selection: Binding { model.preset } set: { model.choose($0) }) {
                ForEach(AccessPreset.allCases, id: \.self) { Text(verbatim: AccessChangeText.preset($0)).tag($0) }
            }
            .pickerStyle(.radioGroup)
            if planner.asksAboutLaterTables, model.preset != .noAccess {
                Toggle(L("Also for tables that are made later"), isOn: Binding { model.includesLater } set: { model.include(later: $0) })
                    .toggleStyle(.checkbox)
            }
        }
    }

    private func section(_ title: String, _ lines: [AccessChangeText.Line]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: title).font(.subheadline).fontWeight(.semibold)
            ForEach(lines, id: \.self) { AccessNote(text: $0.text, symbol: $0.symbol, color: $0.color) }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button(model.hasSent ? L("Close") : L("Cancel")) { onClose() }.keyboardShortcut(.cancelAction).disabled(model.isApplying)
            Button {
                Task { await model.apply() }
            } label: {
                if model.isApplying { ProgressView().controlSize(.small) } else { Text(L("Change Access")) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canApply)
            .startsWrite()
        }
        .padding(10)
    }
}

/// The statements as they will be sent, to read and to copy.
struct StatementPreview: View {
    let statements: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("Statements to run")).font(.subheadline).fontWeight(.semibold)
            Text(verbatim: statements.map { $0 + ";" }.joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(6)
        }
    }
}
