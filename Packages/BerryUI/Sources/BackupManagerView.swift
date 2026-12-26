import AppKit
import BerryCore
import SwiftUI

/// Backup manager tab: a toolbar
/// (New Backup / Restore / Delete / Reveal / Refresh) over the list of a
/// connection's past backups. New Backup opens the object-selection sheet;
/// Restore opens the restore sheet with the selected backup.
struct BackupManagerView: View {
    @Bindable var viewModel: WorkspaceViewModel
    var onClose: () -> Void

    @State private var selection: BackupFile.ID?
    @State private var showNewBackup = false
    @State private var restoreRequest: RestoreRequest?
    @State private var status: String?
    /// The backup that the Trash did not take, with the reason. It is removed
    /// for good only from the question that names it.
    @State private var refused: (file: BackupFile, reason: String)?
    @State private var progress = BackupProgress()
    /// The backup that Delete asks about.
    @State private var deletion: BackupFile?
    @State private var check: Task<Void, Never>?
    /// By the file with its date and size: another one of that name was not
    /// checked.
    @State private var findings: [BackupFile: BackupCheck.Finding] = [:]

    @AppStorage(AppPreference.showsButtonLabels) private var showButtonLabels = true

    /// Off for a view that shows the files it finds in the model.
    private let refreshes: Bool

    init(viewModel: WorkspaceViewModel, onClose: @escaping () -> Void, selection: BackupFile.ID? = nil, refreshes: Bool = true) {
        self.viewModel = viewModel
        self.onClose = onClose
        self.refreshes = refreshes
        _selection = State(initialValue: selection)
    }

    /// The restore sheet with the file it opens with; nil lets the user pick
    /// one.
    private struct RestoreRequest: Identifiable {
        let id = UUID()
        let file: URL?
    }

    private var selectedFile: BackupFile? {
        viewModel.backupFiles.first { $0.id == selection }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content
            ForEach(viewModel.unreachableBackupFolders) { folder in
                Divider()
                unreachableRow(folder)
            }
            if check != nil || status != nil {
                Divider()
                HStack(spacing: 8) {
                    if check != nil {
                        if let fraction = progress.fraction {
                            ProgressView(value: fraction).frame(width: 120)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Text(L("Checking \(progress.label ?? "")…"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Button(L("Stop")) { check?.cancel() }.controlSize(.small)
                    } else if let status {
                        Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(6).help(status)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { if refreshes { viewModel.refreshBackups() } }
        .onDisappear { check?.cancel() }
        .sheet(isPresented: $showNewBackup) { newBackupSheet }
        .sheet(item: $restoreRequest) { request in
            RestoreDumpSheet(
                session: viewModel.session, dataSourceSession: viewModel.dataSourceSession,
                running: viewModel.runningWork, initialFileURL: request.file,
                onDismiss: { restoreRequest = nil },
                onSuccess: { viewModel.refreshSchema(harvestReason: .ownDDL) }
            )
        }
        .confirmationDialog(
            L("Move “\(deletion?.name ?? "")” to the Trash?"),
            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), titleVisibility: .visible, presenting: deletion
        ) { file in
            Button(L("Move to Trash"), role: .destructive) { delete(file, isConfirmed: false) }
            Button(L("Cancel"), role: .cancel) {}
        }
        .confirmationDialog(
            L("“\(refused?.file.name ?? "")” cannot be moved to the Trash."),
            isPresented: Binding(get: { refused != nil }, set: { if !$0 { refused = nil } }), titleVisibility: .visible, presenting: refused
        ) { asked in
            Button(L("Delete Permanently"), role: .destructive) { delete(asked.file, isConfirmed: true) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { asked in
            Text(verbatim: asked.reason + " " + L("Deleting it now cannot be undone."))
        }
    }

    // MARK: Toolbar

    private var isConnected: Bool { viewModel.session != nil || viewModel.dataSourceSession != nil }

    /// Where there is no room for every name, the first three buttons still
    /// have theirs: two of them restore, and their symbols do not say so.
    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            if showButtonLabels {
                tools(namesFirst: true, namesOthers: true)
                tools(namesFirst: true, namesOthers: false)
            }
            tools(namesFirst: false, namesOthers: false)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.bar)
    }

    private func tools(namesFirst: Bool, namesOthers: Bool) -> some View {
        HStack(spacing: 4) {
            toolButton(L("New Backup"), "plus", showsName: namesFirst, enabled: isConnected) {
                showNewBackup = true
            }
            toolButton(L("Restore"), "arrow.up.doc", showsName: namesFirst, enabled: selectedFile != nil && isConnected) {
                restoreRequest = RestoreRequest(file: selectedFile?.url)
            }
            .startsWrite()
            toolButton(L("Restore from File…"), "arrow.counterclockwise.circle", showsName: namesFirst, enabled: isConnected) {
                restoreRequest = RestoreRequest(file: nil)
            }
            .startsWrite()
            toolButton(L("Check"), "checkmark.shield", showsName: namesOthers, enabled: selectedFile != nil && check == nil) {
                if let file = selectedFile { startCheck(of: file) }
            }
            // Not under a restore, which reads the file.
            let isRead = selectedFile.map { viewModel.runningWork.isRestoring($0.name) } ?? true
            toolButton(L("Move to Trash"), "trash", showsName: namesOthers, enabled: !isRead && check == nil) { deletion = selectedFile }
            toolButton(L("Show in Finder"), "folder", showsName: namesOthers, enabled: selectedFile != nil) {
                if let file = selectedFile { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            }
            toolButton(L("Refresh"), "arrow.clockwise", showsName: namesOthers, enabled: true) { viewModel.refreshBackups() }
            Spacer(minLength: 0)
            Button(L("Close"), action: onClose)
        }
    }

    private func toolButton(
        _ title: String, _ icon: String, showsName: Bool, enabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Label(title, systemImage: icon) }
            .buttonStyle(IconButtonStyle(showsLabel: showsName))
            .labelStyle(IconOrTitledLabelStyle(showsTitle: showsName))
            .focusEffectDisabled()
            .disabled(!enabled)
            .help(title)
    }

    // MARK: List

    @ViewBuilder
    private var content: some View {
        if viewModel.backupFiles.isEmpty {
            ContentUnavailableView {
                Label(L("No backups yet"), systemImage: "externaldrive")
            } actions: {
                Button(L("New Backup")) { showNewBackup = true }
                    .disabled(!isConnected)
            }
            .scrollsWhereLow()
        } else {
            Table(viewModel.backupFiles, selection: $selection) {
                TableColumn(L("Name")) { file in
                    Label(file.name, systemImage: file.isBundle ? "shippingbox" : "doc.text").help(file.name)
                }
                .width(min: 120, ideal: 200)
                TableColumn(L("State")) { file in stateCell(file) }
                    .width(min: 70, ideal: 112)
                TableColumn(L("Date")) { file in
                    Text(file.modified, format: .dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
                }
                .width(min: 90, ideal: 118)
                TableColumn(L("Size")) { file in Text(file.size, format: .byteCount(style: .file)) }
                    .width(min: 50, ideal: 70)
                TableColumn(L("Server")) { file in cell(file.details.server) }
                    .width(min: 70, ideal: 115)
                TableColumn(L("Database")) { file in cell(file.details.database) }
                    .width(min: 60, ideal: 80)
                TableColumn(L("Contents")) { file in cell(file.details.contentsText) }
                    .width(min: 60, ideal: 125)
                TableColumn(L("Objects")) { file in cell(file.details.objects.map { $0.formatted() }) }
                    .width(min: 40, ideal: 50)
            }
            if let selectedFile {
                Divider()
                BackupDetailsView(file: selectedFile, finding: findings[selectedFile])
            }
        }
    }

    private func unreachableRow(_ folder: UnreachableBackupFolder) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.questionmark").foregroundStyle(.orange).accessibilityHidden(true)
            Text(L("“\(folder.path)” cannot be reached now, so its backups are not in this list."))
                .font(.caption).lineLimit(2).help(folder.path)
            Spacer()
            Button(L("Forget")) {
                viewModel.backupLocations.forget(folder)
                viewModel.refreshBackups()
            }
            .controlSize(.small)
            .help(L("Leaves the folder out of this list. The backups in it stay."))
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private func cell(_ text: String?) -> some View {
        Text(text ?? L("unknown")).foregroundStyle(text == nil ? .tertiary : .primary).help(text ?? "")
    }

    private func stateCell(_ file: BackupFile) -> some View {
        let isDamaged = file.details.state == .cutOff || findings[file] == .damaged
        return HStack(spacing: 4) {
            if isDamaged {
                Image(systemName: "xmark.octagon").accessibilityHidden(true).foregroundStyle(.red)
            } else if file.details.state == .incomplete {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true).foregroundStyle(.orange)
            }
            Text(isDamaged ? L("Damaged") : file.details.stateText)
        }
    }

    // MARK: New Backup sheet

    @ViewBuilder
    private var newBackupSheet: some View {
        if let session = viewModel.session {
            BackupSheet(
                // The database of the list, also when the editor moves the
                // connection while the sheet is open.
                session: session.requiring(database: viewModel.listedDatabase),
                objects: viewModel.objects,
                location: viewModel.backupLocations.current,
                locations: viewModel.backupLocations,
                running: viewModel.runningWork,
                onCreated: { showNewBackup = false; viewModel.refreshBackups() },
                onCancel: { showNewBackup = false }
            )
        } else if let ds = viewModel.dataSourceSession {
            DataSourceBackupSheet(
                session: ds,
                database: viewModel.collections.first?.database,
                collections: viewModel.collections.map(\.name),
                location: viewModel.backupLocations.current,
                locations: viewModel.backupLocations,
                running: viewModel.runningWork,
                onCreated: { showNewBackup = false; viewModel.refreshBackups() },
                onCancel: { showNewBackup = false }
            )
        } else {
            Text(L("No connection")).padding()
        }
    }

    // MARK: Check

    /// Reads the backup from its start to its end. No connection is needed.
    private func startCheck(of file: BackupFile) {
        status = nil
        findings[file] = nil
        progress.reset()
        progress.label = file.name
        let progress = progress, name = file.name
        let onProgress: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor in progress.update(done: Int(fraction * 1000), total: 1000, label: name) }
        }
        check = Task {
            do {
                let finding = if file.isBundle {
                    try await DataSourceBackupService.check(file.url, progress: onProgress)
                } else {
                    try await BackupCheck.run(file.url, progress: onProgress).finding
                }
                findings[file] = finding
                status = checkText(finding)
            } catch is CancellationError {
                status = L("The check was stopped.")
            } catch { status = error.localizedDescription }
            check = nil
            if let status { NSAccessibility.announce(status) }
        }
    }

    // MARK: Delete

    private func delete(_ file: BackupFile, isConfirmed: Bool) {
        do {
            switch try viewModel.deleteBackup(file, isConfirmed: isConfirmed) {
            case .inTrash: (selection, status) = (nil, L("“\(file.name)” is in the Trash."))
            case .removed: (selection, status) = (nil, L("“\(file.name)” was deleted."))
            case .refused(let reason):
                refused = (file, reason)
                status = nil
            }
        } catch { status = error.localizedDescription }
        if let status { NSAccessibility.announce(status) }
    }
}
