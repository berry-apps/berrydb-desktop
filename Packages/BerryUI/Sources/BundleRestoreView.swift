import BerryDataSourceKit
import SwiftUI

/// The collections of a backup of a document, vector or search store, and
/// what a restore does with each.
struct BundleRestoreChoices {
    let kind: DataSourceKind
    let entries: [DataSourceBackupService.Entry]
    let missing: [DataSourceBackupService.Missing]
    /// The ones that are already in the store.
    let existing: Set<String>
    /// By name, for every collection: one that appears after the question was
    /// shown is left alone too.
    var choices: [String: DataSourceBackupService.Existing] {
        // It was agreed to what the box said before. The box names only the
        // first collections, so its text can stay the same.
        didSet { isAgreed = false }
    }
    /// The box with what changes is ticked.
    var isAgreed = false

    init(
        kind: DataSourceKind, entries: [DataSourceBackupService.Entry], missing: [DataSourceBackupService.Missing] = [],
        existing: Set<String>
    ) {
        self.kind = kind
        self.entries = entries
        self.missing = missing
        self.existing = existing.intersection(entries.map(\.name))
        choices = Dictionary(entries.map { ($0.name, .skip) }) { $1 }
    }

    init(of bundle: URL, for session: DataSourceSession) async throws {
        let contents = try DataSourceBackupService.contents(of: bundle, for: session)
        let there = try await session.live.sending(isWrite: false) { try await $0.listCollections().map(\.name) }
        self.init(
            kind: session.kind, entries: contents.entries, missing: contents.missing, existing: Set(there)
        )
    }

    /// What it does with all that are there, nil when they differ.
    var common: DataSourceBackupService.Existing? {
        let found = Set(existing.compactMap { choices[$0] })
        return found.count == 1 ? found.first : nil
    }

    mutating func choose(_ choice: DataSourceBackupService.Existing) {
        for entry in entries where existing.contains(entry.name) {
            choices[entry.name] = choice == .replace && replaceProblem(of: entry) != nil ? .skip : choice
        }
    }

    /// Why the bundle cannot take the place of what is there.
    func replaceProblem(of entry: DataSourceBackupService.Entry) -> String? {
        DataSourceBackupService.replaceProblem(of: entry, missing: missing)
    }

    /// What the copy of a collection will lack.
    func lacks(_ entry: DataSourceBackupService.Entry) -> String? {
        let lines = missing.filter { $0.name == entry.name }.map { $0.item.name + ": " + $0.reason }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func names(_ choice: DataSourceBackupService.Existing) -> [String] {
        entries.map(\.name).filter { existing.contains($0) && choices[$0] == choice }
    }

    /// What the user agrees to; nil when nothing that is there changes.
    var confirmation: String? {
        func list(_ names: [String]) -> String {
            let first = names.prefix(5).joined(separator: ", ")
            return names.count > 5 ? first + " " + L("and \(names.count - 5) more") : first
        }
        let replaced = names(.replace), added = names(.add)
        let lost = missing.filter { $0.part == .other && replaced.contains($0.name) }.map(\.item.name)
        var lines: [String] = []
        if !replaced.isEmpty { lines.append(L("Drop with everything in them: \(list(replaced))")) }
        if !replaced.isEmpty, dropsFirst {
            lines.append(L("They are dropped before the new ones are filled. If the restore is cut off then, their data is gone."))
        }
        if !lost.isEmpty { lines.append(L("Lost for good, because the backup does not hold it: \(list(lost))")) }
        if !added.isEmpty { lines.append(L("Add documents to: \(list(added))")) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Whether a collection is dropped before the new one is filled.
    var dropsFirst: Bool {
        entries.contains { choices[$0.name] == .replace && DataSourceBackupService.dropsFirst($0, kind: kind) }
    }

    /// Whether a restore has anything to do.
    var restoresAny: Bool { entries.contains { !existing.contains($0.name) || choices[$0.name] != .skip } }

    var isReady: Bool { restoresAny && (isAgreed || confirmation == nil) }

    /// Why the copies will not be like the originals.
    var note: String? {
        guard missing.isEmpty, !entries.isEmpty, entries.allSatisfy({ $0.definition == nil }) else { return nil }
        return kind == .vector
            ? L("This backup is from an earlier version. It holds points and the size of their vector, but no payload indexes, no other settings, and no named or sparse vectors.")
            : L("This backup is from an earlier version. It holds the documents, but not the indexes and settings.")
    }

    /// What Add does with a document whose id is there.
    var addText: String {
        kind == .document
            ? L("Add keeps what is there: a document whose _id exists is not restored.")
            : L("Add writes over documents that have the same id and keeps the others.")
    }

    var replaceText: String {
        let leftover = L("If BerryDB is closed meanwhile, a collection with “-berry-restore-” in its name can stay behind.")
        if kind != .document {
            return L("Replace drops the old collection before the new one is filled. If the restore is cut off then, the old data is gone.")
                + " " + leftover
        }
        var lines = [
            L("Replace fills a new collection first and then puts it in the place of the old one. If that fails, the old one stays."),
            L("Until then the server needs room for both."),
        ]
        if entries.contains(where: { existing.contains($0.name) && DataSourceBackupService.dropsFirst($0, kind: kind) }) {
            lines.append(L("A view or a time series is dropped first; if the restore is cut off then, its data is gone."))
        }
        return (lines + [leftover]).joined(separator: " ")
    }
}

struct BundleRestoreView: View {
    @Binding var bundle: BundleRestoreChoices

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("Collections in this backup: \(bundle.entries.count)")).font(.callout.weight(.medium))
                Spacer()
                if bundle.existing.count > 1 {
                    picker(L("All that are already here"), selection: Binding(get: { bundle.common }, set: { choice in
                        if let choice { bundle.choose(choice) }
                    }))
                }
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(bundle.entries, id: \.name) { row($0) }
                }
            }
            .frame(minHeight: 60, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            if !bundle.existing.isEmpty {
                caption(bundle.addText + " " + bundle.replaceText)
            }
            if !bundle.restoresAny, !bundle.entries.isEmpty {
                caption(L("Every collection is skipped, so there is nothing to restore."))
            }
            if let note = bundle.note { caption(note) }
            if !bundle.missing.isEmpty {
                caption(L("Not in this backup: \(bundle.missing.count)"))
                ForEach(bundle.missing.map(\.item).prefix(3), id: \.self) { caption($0.name + ": " + $0.reason) }
            }
        }
    }

    private func row(_ entry: DataSourceBackupService.Entry) -> some View {
        let isThere = bundle.existing.contains(entry.name)
        let problem = isThere ? bundle.replaceProblem(of: entry) : nil
        return HStack {
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle).help(entry.name)
                    if let lacks = bundle.lacks(entry) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(lacks).accessibilityLabel(lacks)
                    }
                }
                if let problem { caption(L("It cannot be replaced. \(problem)")) }
            }
            Spacer()
            if let documents = entry.documents {
                Text(L("\(documents) document(s)")).font(.caption).foregroundStyle(.secondary)
            }
            Group {
                if isThere {
                    picker(
                        entry.name, choices: problem == nil ? DataSourceBackupService.Existing.allCases : [.skip, .add],
                        selection: Binding(get: { bundle.choices[entry.name] }, set: { bundle.choices[entry.name] = $0 })
                    )
                    .labelsHidden()
                } else {
                    Text(L("New collection")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 96, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, problem == nil ? 0 : 4)
        .frame(minHeight: 26)
    }

    private func picker(
        _ label: String, choices: [DataSourceBackupService.Existing] = DataSourceBackupService.Existing.allCases,
        selection: Binding<DataSourceBackupService.Existing?>
    ) -> some View {
        Picker(label, selection: selection) {
            // Shown only while the collections differ.
            if selection.wrappedValue == nil { Text(L("Mixed")).tag(DataSourceBackupService.Existing?.none) }
            ForEach(choices, id: \.self) { choice in
                Text(Self.text(choice)).tag(Optional(choice))
            }
        }
        .controlSize(.small)
        .fixedSize()
    }

    private static func text(_ choice: DataSourceBackupService.Existing) -> String {
        switch choice {
        case .skip: L("Skip")
        case .add: L("Add")
        case .replace: L("Replace")
        }
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}
