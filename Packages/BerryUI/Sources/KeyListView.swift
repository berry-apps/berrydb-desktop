import BerryKeyValueKit
import SwiftUI

/// The keys that were scanned, as a tree of the prefixes they share or as a
/// plain list, and how many of all keys that is.
struct KeyListView: View {
    let model: KeyBrowserModel

    @State private var separator = ""
    @FocusState private var isSeparatorFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            viewPicker
            Divider()
            // With keys in the list, a refused delete or switch would
            // otherwise look like nothing happened.
            if let message = model.message, !model.rows.isEmpty { KeyValueNotice(text: message) }
            keys.frame(maxHeight: .infinity)
            Divider()
            if let selection = model.selection {
                KeySelectionBar(model: model, selection: selection)
                Divider()
            }
            scanBar
        }
        .onAppear { separator = model.separator }
    }

    private var viewPicker: some View {
        HStack(spacing: BerryTheme.Space.sm) {
            Picker(L("Show as"), selection: Binding(
                get: { model.isTree }, set: { isTree in Task { await model.setTree(isTree) } }
            )) {
                Text(L("Tree")).tag(true)
                Text(L("List")).tag(false)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            if model.isTree {
                Text(L("Separator")).font(.caption).foregroundStyle(.secondary)
                TextField(L("Separator"), text: $separator)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 44)
                    .focused($isSeparatorFocused)
                    .onSubmit(useSeparator)
                    .onChange(of: isSeparatorFocused) { if !isSeparatorFocused { useSeparator() } }
                    .help(L("What stands between the levels of a key name"))
            }
            Spacer(minLength: 0)
        }
        .padding(BerryTheme.Space.sm)
    }

    private func useSeparator() {
        Task {
            await model.setSeparator(separator)
            separator = model.separator
        }
    }

    @ViewBuilder
    private var keys: some View {
        if !model.rows.isEmpty {
            list
        } else if model.isScanning {
            ProgressView().frame(maxWidth: .infinity)
        } else if let message = model.message {
            ContentUnavailableView(L("Scan failed"), systemImage: "xmark.octagon", description: Text(message))
        } else {
            ContentUnavailableView(L("No keys"), systemImage: "memorychip", description: Text(
                model.hasMore ? L("None of the keys looked at so far match. There are more on the server.") : L("Matching keys appear here")
            ))
        }
    }

    private var list: some View {
        ScrollViewReader { scroller in
            List(model.rows, selection: Binding(get: { model.selection }, set: { model.select($0) })) { row in
                KeyRowView(model: model, row: row)
            }
            .onKeyPress(.rightArrow) {
                Task { await model.stepIn() }
                return .handled
            }
            .onKeyPress(.leftArrow) {
                Task { await model.stepOut() }
                return .handled
            }
            .onChange(of: model.reveals) {
                if let selection = model.selection { scroller.scrollTo(selection) }
            }
        }
    }

    private var scanBar: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            let count = model.count.formatted()
            Text(progress(count)).font(.caption).foregroundStyle(.secondary)
            if model.isScanning {
                HStack {
                    ProgressView().controlSize(.small)
                    Button(L("Stop")) { model.stopScan() }
                }
            } else if model.hasMore {
                HStack {
                    Button(L("Load More")) { Task { await model.loadMore() } }
                    Button(L("Scan All")) { Task { await model.scanAll() } }
                }
            }
        }
        .buttonStyle(.compact)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(BerryTheme.Space.sm)
    }

    /// With a pattern the server goes through many keys for each that it
    /// lists, so the number says nothing about how far it came.
    private func progress(_ count: String) -> String {
        guard model.hasMore else { return L("\(count) keys") }
        return model.isFiltered ? L("\(count) keys found, more on the server") : L("\(count) keys scanned, more on the server")
    }
}

/// What can be asked about the selected key or folder.
private struct KeySelectionBar: View {
    let model: KeyBrowserModel
    let selection: KeyBrowserModel.Row.ID

    var body: some View {
        VStack(alignment: .leading, spacing: BerryTheme.Space.xs) {
            if let memory = model.memory[selection] {
                Text(Self.text(for: memory)).font(.caption).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { buttons }
                VStack(alignment: .leading) { buttons }
            }
        }
        .buttonStyle(.compact)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(BerryTheme.Space.sm)
    }

    @ViewBuilder
    private var buttons: some View {
        if model.measuring == selection {
            HStack {
                ProgressView().controlSize(.small)
                Button(L("Stop")) { model.cancelMeasuring() }
            }
        } else {
            Button(L("Measure Memory")) { Task { await model.measure(selection) } }
                .help(L("Asks the server how much memory each of the scanned keys takes"))
        }
        if case .folder(let folder) = selection, !isComplete, !model.isScanning {
            if model.pattern(for: folder) != nil {
                Button(L("Scan This Folder")) { Task { await model.scanFolder(folder) } }
            } else {
                Text(L("With this pattern a folder cannot be scanned by itself."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var isComplete: Bool {
        guard let row = model.rows.first(where: { $0.id == selection }) else { return false }
        if case .folder(_, let isComplete, _) = row.content { return isComplete }
        return true
    }

    static func text(for memory: KeyBrowserModel.Memory) -> String {
        let size = memory.bytes.formatted(.byteCount(style: .memory))
        guard memory.keys != 1 else { return size }
        return memory.measured == memory.keys
            ? L("\(size) in \(memory.keys.formatted()) keys")
            : L("\(size) in \(memory.measured.formatted()) of \(memory.keys.formatted()) keys")
    }
}

private struct KeyRowView: View {
    let model: KeyBrowserModel
    let row: KeyBrowserModel.Row

    var body: some View {
        Group {
            switch row.content {
            case .folder(let count, let isComplete, let isOpen):
                folder(count: isComplete ? count.formatted() : count.formatted() + "+", isComplete: isComplete, isOpen: isOpen)
            case .key(let type):
                if case .key(let key) = row.id { keyRow(key, type) }
            case .more(let hidden):
                Button(L("Show more of the \(hidden.formatted()) hidden rows")) {
                    if case .more(let folder) = row.id { Task { await model.showMore(of: folder) } }
                }
                .buttonStyle(.link)
            }
        }
        .padding(.leading, CGFloat(row.level) * 14)
    }

    @ViewBuilder
    private func folder(count: String, isComplete: Bool, isOpen: Bool) -> some View {
        let toggle: () -> Void = {
            if case .folder(let folder) = row.id { Task { await model.setOpen(folder, !isOpen) } }
        }
        HStack(spacing: BerryTheme.Space.xs) {
            Button { toggle() } label: {
                Image(systemName: "chevron.right").rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 14, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Image(systemName: "folder").foregroundStyle(.secondary)
            Text(row.name.rowText).lineLimit(1).truncationMode(.middle).help(row.name.rowText)
            Spacer()
            Text(count).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .help(isComplete ? L("All keys of this folder were found") : L("More keys of this folder can be on the server"))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isComplete
            ? L("Folder \(row.name.rowText), level \(row.level + 1), \(count) keys")
            : L("Folder \(row.name.rowText), level \(row.level + 1), at least \(String(count.dropLast())) keys"))
        .accessibilityValue(isOpen ? L("open") : L("closed"))
        .accessibilityAction { toggle() }
    }

    private func keyRow(_ key: KeyValueBytes, _ type: KeyValueType) -> some View {
        HStack {
            // A key that ends with the separator has nothing left to show in
            // its folder.
            Text(row.name.data.isEmpty ? key.rowText : row.name.rowText).lineLimit(1).truncationMode(.middle)
                .help(key.rowText)
                .accessibilityLabel(L("Key \(key.rowText), level \(row.level + 1)"))
            Spacer()
            KeyValueTypeBadge(type: type)
            if model.capabilities.write {
                KeyValueWriteButton(role: .destructive) {
                    await model.delete(key)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .iconName(L("Delete"), spoken: L("Delete \(key.rowText)"))
                .disabled(model.isDeleting)
            }
        }
    }
}
