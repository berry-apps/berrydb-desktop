import BerryCore
import BerryDriverKit
import SwiftUI

/// "New Backup" sheet for a SQL connection — presented from the
/// Backup manager. Pick a name, which objects, and structure/data; writes a
/// `.sql` dump into the connection's managed backups directory.
struct BackupSheet: View {
    let session: Session
    let objects: [SchemaObject]
    /// Nil when the folder is fixed.
    let locations: BackupLocations?
    let running: RunningWorkList
    var onCreated: () -> Void
    var onCancel: () -> Void

    @State private var name: String
    @State private var selected: Set<String>
    @State private var includeStructure = true
    @State private var includeData = true
    @State private var isRunning = false
    @State private var work: RunningWorkList.Work?
    @State private var status: String?
    @State private var progress = BackupProgress()
    /// What the finished backup does not hold; empty until there is one.
    @State private var leftOut: [SchemaDump.LeftOut] = []
    @State private var reading: BackupReadingModel
    @State private var isCompressed = false
    @State private var location: BackupLocation

    init(
        session: Session, objects: [SchemaObject], location: BackupLocation, locations: BackupLocations? = nil,
        running: RunningWorkList, reading: BackupReadingModel = BackupReadingModel(),
        onCreated: @escaping () -> Void, onCancel: @escaping () -> Void
    ) {
        self.session = session
        self.objects = objects
        self.locations = locations
        _location = State(initialValue: location)
        self.running = running
        self.onCreated = onCreated
        self.onCancel = onCancel
        _name = State(initialValue: BackupsFolder.freeName(
            BackupsFolder.proposedName(session.databaseTitle(), connection: session.displayName), isBundle: false, in: location.url
        ))
        _selected = State(initialValue: Set(objects.map(\.id)))
        _reading = State(initialValue: reading)
    }

    var body: some View {
        if leftOut.isEmpty { form } else { report }
    }

    /// Shown instead of closing, so that a backup with a hole in it does not
    /// look like a whole one.
    private var report: some View {
        VStack(spacing: 0) {
            Label(L("The backup is saved, but it is not complete"), systemImage: "exclamationmark.triangle")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            Divider()
            List(leftOut, id: \.self) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(item.kind) \(item.name)").textSelection(.enabled)
                    Text(leftOutReason(item)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            HStack {
                Text(L("The backup file names these, too.")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("Done"), action: onCreated)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(12)
        }
        .frame(width: 500, height: 480)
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
                HStack(spacing: 16) {
                    Toggle(L("Structure"), isOn: $includeStructure)
                    Toggle(L("Data"), isOn: $includeData)
                }
            }
            .disabled(isRunning)
            .padding(.horizontal, 12).padding(.top, 8)

            BackupReadingView(model: reading)
                .disabled(isRunning)
                .padding(.horizontal, 12).padding(.top, 8)

            HStack {
                Text(L("Objects")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("Select All")) { selected = Set(objects.map(\.id)) }.buttonStyle(.link)
                Button(L("Deselect All")) { selected = [] }.buttonStyle(.link)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)

            List {
                ForEach(objects) { object in
                    Toggle(isOn: binding(for: object.id)) {
                        HStack(spacing: 6) {
                            Image(systemName: icon(object.kind)).foregroundStyle(.secondary).frame(width: 16)
                            Text(object.name)
                            Text(object.kind.rawValue).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            Divider()
            HStack(spacing: 8) {
                if isRunning {
                    progressIndicator
                } else if let status {
                    Text(status).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
                Spacer()
                Button(L("Cancel")) {
                    work?.stop()
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button(L("Create"), action: create)
                    .buttonStyle(.borderedProminent)
                    .disabled(isRunning || reading.way == nil || name.trimmingCharacters(in: .whitespaces).isEmpty
                        || selected.isEmpty || (!includeStructure && !includeData))
            }
            .padding(12)
        }
        .connectionWaitBanner(session)
        .quittingAsks(while: isRunning)
        .frame(width: 500, height: 600)
        .task { if reading.state == .checking { await reading.check(session) } }
    }

    @ViewBuilder
    private var progressIndicator: some View {
        if let fraction = progress.fraction {
            ProgressView(value: fraction).frame(width: 120)
        } else {
            ProgressView().controlSize(.small)
        }
        if let label = progress.label {
            Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func binding(for id: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(id) },
            set: { on in if on { selected.insert(id) } else { selected.remove(id) } }
        )
    }

    private func icon(_ kind: SchemaObjectKind) -> String {
        switch kind {
        case .table: "tablecells"
        case .view: "rectangle.on.rectangle"
        case .function, .procedure: "function"
        case .trigger: "bolt"
        case .index: "list.bullet.indent"
        }
    }

    func create() {
        // All of them stand for the whole database, with what the list does
        // not show, such as types and other schemas.
        let chosen = objects.allSatisfy { selected.contains($0.id) } ? nil : objects.filter { selected.contains($0.id) }
        let url = BackupsFolder.url(for: name, isBundle: false, isCompressed: isCompressed, in: location.url)
        let location = location
        let way = reading.way ?? .ownConnection(promised: nil)
        isRunning = true
        status = nil
        progress.reset()
        let progress = progress
        work = running.start(.runningBackup(of: url.lastPathComponent)) { _ in
            // Keeps the folder open for the app.
            defer { withExtendedLifetime(location) {} }
            guard await ReplaceBackupAlert.mayWrite(to: url) else { return isRunning = false }
            do {
                let result = try await BackupService.backUp(
                    session,
                    objects: chosen,
                    options: .init(includeStructure: includeStructure, includeData: includeData, isCompressed: isCompressed),
                    way: way,
                    to: url,
                    progress: { done, total, label in
                        Task { @MainActor in progress.update(done: done, total: total, label: label) }
                    }
                )
                if result.leftOut.isEmpty { onCreated() } else { leftOut = result.leftOut }
            } catch is PartialFile.AlreadyBeingWritten {
                status = L("Another backup is being written under this name. Choose another name.")
            } catch {
                if !reading.take(error) { status = writeFailureMessage(error) }
            }
            isRunning = false
        }
    }
}
