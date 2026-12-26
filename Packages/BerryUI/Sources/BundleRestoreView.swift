import BerryDataSourceKit
import SwiftUI

/// The collections of a backup of a document, vector or search store, and
/// what a restore does with each.
struct BundleRestoreChoices {
    let kind: DataSourceKind
    let entries: [DataSourceBackupService.Entry]
    let missing: [BackupDetails.Missing]
    /// The ones that are already in the store.
    let existing: Set<String>
    /// By name, for every collection: one that appears after the question was
    /// shown is left alone too.
    var choices: [String: DataSourceBackupService.Existing]

    init(
        kind: DataSourceKind, entries: [DataSourceBackupService.Entry], missing: [BackupDetails.Missing] = [],
        existing: Set<String>
    ) {
        self.kind = kind
        self.entries = entries
        self.missing = missing
        self.existing = existing.intersection(entries.map(\.name))
        choices = Dictionary(entries.map { ($0.name, .skip) }) { $1 }
    }

    init(of bundle: URL, for session: DataSourceSession) async throws {
        let entries = try DataSourceBackupService.entries(of: bundle, for: session)
        let there = try await session.connection.listCollections().map(\.name)
        self.init(
            kind: session.kind, entries: entries, missing: DataSourceBackupService.details(of: bundle)?.missing ?? [],
            existing: Set(there)
        )
    }

    /// What it does with all that are there, nil when they differ.
    var common: DataSourceBackupService.Existing? {
        let found = Set(existing.compactMap { choices[$0] })
        return found.count == 1 ? found.first : nil
    }

    mutating func choose(_ choice: DataSourceBackupService.Existing) {
        for name in existing { choices[name] = choice }
    }

    /// Whether a restore has anything to do.
    var restoresAny: Bool { entries.contains { !existing.contains($0.name) || choices[$0.name] != .skip } }

    /// Whether it touches what is there.
    var changesExisting: Bool { existing.contains { choices[$0] != .skip } }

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
                caption(bundle.addText + " " + L("Replace drops the collection with everything in it and creates it again."))
            }
            if let note = bundle.note { caption(note) }
            if !bundle.missing.isEmpty {
                caption(L("Not in this backup: \(bundle.missing.count)"))
                ForEach(bundle.missing.prefix(3), id: \.self) { caption($0.name + ": " + $0.reason) }
            }
        }
    }

    private func row(_ entry: DataSourceBackupService.Entry) -> some View {
        HStack {
            Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle).help(entry.name)
            Spacer()
            if let documents = entry.documents {
                Text(L("\(documents) document(s)")).font(.caption).foregroundStyle(.secondary)
            }
            Group {
                if bundle.existing.contains(entry.name) {
                    picker(entry.name, selection: Binding(get: { bundle.choices[entry.name] }, set: { bundle.choices[entry.name] = $0 }))
                        .labelsHidden()
                } else {
                    Text(L("New")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 96, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
    }

    private func picker(_ label: String, selection: Binding<DataSourceBackupService.Existing?>) -> some View {
        Picker(label, selection: selection) {
            // Shown only while the collections differ.
            if selection.wrappedValue == nil { Text(L("Mixed")).tag(DataSourceBackupService.Existing?.none) }
            ForEach(DataSourceBackupService.Existing.allCases, id: \.self) { choice in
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
