import BerryCore
import Foundation
import SwiftUI

/// "New Backup" sheet for a Mongo/Qdrant connection — presented
/// from the Backup manager. Pick a name and which collections; writes a bundle
/// directory (manifest + NDJSON per collection) into the managed backups folder.
struct DataSourceBackupSheet: View {
    let session: DataSourceSession
    let collections: [String]
    /// Nil when the folder is fixed.
    let locations: BackupLocations?
    let running: RunningWorkList
    var onCreated: () -> Void
    var onCancel: () -> Void

    @State private var name: String
    @State private var selected: Set<String>
    @State private var isRunning = false
    @State private var work: RunningWorkList.Work?
    @State private var status: String?
    @State private var progress = BackupProgress()
    /// Nil until there is one that something has to be said about.
    @State private var finished: FinishedBackup?

    @State private var isCompressed = false
    @State private var location: BackupLocation

    init(
        session: DataSourceSession, database: String? = nil, collections: [String], location: BackupLocation,
        locations: BackupLocations? = nil, running: RunningWorkList,
        onCreated: @escaping () -> Void, onCancel: @escaping () -> Void
    ) {
        self.session = session
        self.collections = collections
        self.locations = locations
        _location = State(initialValue: location)
        self.running = running
        self.onCreated = onCreated
        self.onCancel = onCancel
        _name = State(initialValue: BackupsFolder.freeName(
            BackupsFolder.proposedName(database, connection: session.displayName), isBundle: true, in: location.url
        ))
        _selected = State(initialValue: Set(collections))
    }

    var body: some View {
        if let finished {
            IncompleteBackupView(missing: finished.missing, otherName: finished.otherName, onDone: onCreated)
        } else {
            form
        }
    }

    private var form: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L("New Backup"), systemImage: "plus.rectangle.on.folder").font(.headline)
                Spacer()
            }
            .padding(12)
            Divider()

            Form {
                BackupDestinationFields(name: $name, isCompressed: $isCompressed, location: $location, locations: locations)
                if session.kind != .document {
                    Text(roundingText).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(isRunning)
            .padding(.horizontal, 12).padding(.top, 8)

            HStack {
                Text(L("Collections")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("Select All")) { selected = Set(collections) }.buttonStyle(.link)
                Button(L("Deselect All")) { selected = [] }.buttonStyle(.link)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)

            List {
                ForEach(collections, id: \.self) { collection in
                    Toggle(isOn: binding(for: collection)) {
                        HStack(spacing: 6) {
                            Image(systemName: session.kind == .vector ? "point.3.filled.connected.trianglepath.dotted" : "tray.full").accessibilityHidden(true)
                                .foregroundStyle(.secondary).frame(width: 16)
                            Text(collection)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            Divider()
            HStack(spacing: 8) {
                if isRunning {
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction).frame(width: 120)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    if let label = progress.label {
                        Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                } else if let status {
                    Text(status).font(.caption).foregroundStyle(.red).lineLimit(3)
                }
                Spacer()
                Button(L("Cancel")) {
                    work?.stop()
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button(L("Create"), action: create)
                    .buttonStyle(.borderedProminent)
                    .disabled(isRunning || name.trimmingCharacters(in: .whitespaces).isEmpty || selected.isEmpty)
            }
            .padding(12)
        }
        .quittingAsks(while: isRunning)
        .frame(width: 500, height: 500)
    }

    private func binding(for name: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(name) },
            set: { on in if on { selected.insert(name) } else { selected.remove(name) } }
        )
    }

    func create() {
        let chosen = collections.filter { selected.contains($0) }
        let url = BackupsFolder.url(for: name, isBundle: true, in: location.url)
        let location = location, isCompressed = isCompressed
        let stamp = ISO8601DateFormatter().string(from: Date())
        isRunning = true
        status = nil
        progress.reset()
        let progress = progress
        work = running.start(.runningBackup(of: url.lastPathComponent)) { _ in
            // Keeps the folder open for the app.
            defer { withExtendedLifetime(location) {} }
            do {
                let place = BackupPlace(url)
                guard try await ReplaceBackupAlert.mayWrite(to: url, progress: progress) else { return isRunning = false }
                try await DataSourceBackupService.backup(
                    session: session, collections: chosen, to: url, createdAt: stamp, isCompressed: isCompressed,
                    makingRoom: { place.makeRoom(at: $0) },
                    progress: { done, total, label in
                        Task { @MainActor in progress.update(done: done, total: total, label: label) }
                    }
                )
                let written = place.savedInstead ?? url
                finished = FinishedBackup(
                    missing: DataSourceBackupService.details(of: written)?.missing ?? [], otherName: place.savedInstead?.lastPathComponent
                )
                if finished == nil { onCreated() }
            } catch is PartialFile.AlreadyBeingWritten {
                status = L("Another backup is being written under this name. Choose another name.")
            } catch let error as PartialFile.FolderNotWritable {
                status = L("BerryDB is not allowed to save in “\(error.folder)”. Choose another folder, or change its permissions in the Finder.")
            } catch {
                status = error.localizedDescription
            }
            isRunning = false
        }
    }
}
