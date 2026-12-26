import AppKit
import BerryKeyValueKit
import SwiftUI

/// The console of a key-value connection.
struct KeyConsoleView: View {
    let model: KeyConsoleModel
    /// The database of the key list, where a name in a reply is opened.
    let listDatabase: Int
    let onOpenKey: (KeyValueBytes) -> Void

    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(spacing: 0) {
            transcript
            Divider()
            if let problem = model.problem ?? model.state.unknown { KeyValueNotice(text: problem) }
            if model.state.isDatabaseKnown, model.database != listDatabase, !model.isRunning { otherDatabase }
            typing
        }
        .onAppear { isTyping = true }
    }

    // MARK: Replies

    @ViewBuilder
    private var transcript: some View {
        if model.entries.isEmpty {
            ContentUnavailableView(L("Console"), systemImage: "terminal", description: Text(
                L("Type a command and press Return. Pasted lines run one after the other.")
            ))
            .frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.entries) { entry in entryView(entry) }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .font(.system(.body, design: .monospaced))
        }
    }

    @ViewBuilder
    private func entryView(_ entry: KeyConsoleModel.Entry) -> some View {
        if case .notRun(let lines) = entry.outcome {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Not run, because of the error above:"))
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line).textSelection(.enabled).padding(.leading, 14)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.top, 8)
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: entry.prompt).foregroundStyle(.secondary)
                Text(verbatim: entry.command).fontWeight(.semibold).textSelection(.enabled)
                Spacer(minLength: 0)
                if entry.outcome == .reply {
                    Button { copy(KeyReplyLine.text(of: entry.reply)) } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help(L("Copy the whole reply"))
                        .accessibilityLabel(L("Copy the whole reply"))
                }
            }
            .padding(.top, 8)
            switch entry.outcome {
            case .running:
                ProgressView().controlSize(.small)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
            case .reply, .notRun:
                if entry.refusedCommands > 0 {
                    Label(
                        L("Commands of the transaction that failed: \(entry.refusedCommands). The others were carried out."),
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.red).textSelection(.enabled)
                }
                ForEach(entry.lines) { line in lineView(line, in: entry) }
                if entry.lines.count < entry.lineCount {
                    HStack {
                        Text(L("\(entry.lines.count.formatted()) of \(entry.lineCount.formatted()) lines")).foregroundStyle(.secondary)
                        Button(L("Show More")) { model.showMore(of: entry.id) }.buttonStyle(.link)
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func lineView(_ line: KeyReplyLine, in entry: KeyConsoleModel.Entry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !line.label.isEmpty { Text(verbatim: line.label).foregroundStyle(.secondary) }
            // A key of another database would open one of the same name here.
            if entry.database == listDatabase, let key = entry.key(in: line) {
                Button { onOpenKey(key) } label: { Text(verbatim: line.text) }
                    .buttonStyle(.link)
                    .help(L("Open this key"))
            } else {
                Text(verbatim: line.text)
                    .foregroundStyle(line.kind == .error ? AnyShapeStyle(.red) : line.kind == .missing ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .textSelection(.enabled)
            }
        }
        .padding(.leading, CGFloat(line.level) * 20)
        .contextMenu {
            Button(L("Copy")) { copy(line.bytes?.text ?? line.text) }
            if let bytes = line.bytes, entry.database == listDatabase {
                Button(L("Open as Key")) { onOpenKey(bytes) }
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Typing

    private var otherDatabase: some View {
        Text(L("The console is on database \(model.database), the key list on \(listDatabase). Names in replies open only when both are the same."))
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.top, 8)
    }

    private var typing: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            if let warning = model.warning {
                Text(warning).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            help
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: model.state.prompt).foregroundStyle(.secondary)
                TextField(L("Command"), text: Bindable(model).input, axis: .vertical)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($isTyping)
                    .onSubmit {
                        model.run()
                        isTyping = true
                    }
                    .onKeyPress(.upArrow) { model.recall(-1) ? .handled : .ignored }
                    .onKeyPress(.downArrow) { model.recall(1) ? .handled : .ignored }
                    .onKeyPress(.tab) {
                        guard let first = model.suggestions.first else { return .ignored }
                        model.complete(first)
                        return .handled
                    }
                if model.isRunning {
                    Button(L("Stop")) { model.stop() }
                        .buttonStyle(.compact)
                        .help(L("Closes the connection of the console, which ends the command"))
                } else {
                    Button(L("Run")) { model.run() }
                        .buttonStyle(.compactRun)
                        .disabled(model.input.allSatisfy(\.isWhitespace))
                    Button { model.clear() } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .help(L("Clear the replies"))
                        .accessibilityLabel(L("Clear the replies"))
                        .disabled(model.entries.isEmpty)
                }
            }
            .font(.system(.body, design: .monospaced))
        }
        .padding(10)
    }

    @ViewBuilder
    private var help: some View {
        let suggestions = model.suggestions
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(suggestions, id: \.name) { command in
                    Button { model.complete(command) } label: { commandLine(command) }.buttonStyle(.plain)
                }
            }
        } else if let hint = model.hint {
            commandLine(hint)
        }
    }

    private func commandLine(_ command: KeyValueCommandInfo) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: command.name).fontWeight(.semibold)
            Text(verbatim: command.syntax).foregroundStyle(.secondary)
        }
        .font(.system(.caption, design: .monospaced))
        .lineLimit(1)
    }
}
