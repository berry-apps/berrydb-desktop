import AppKit
import BerryCore
import SwiftUI

/// Backup manager tab: an icon toolbar
/// (New Backup / Restore / Delete / Reveal / Refresh) over the list of a
/// connection's past backups. New Backup opens the object-selection sheet;
/// Restore opens the restore sheet with the selected `.sql` backup, or runs
/// the selected Mongo/Qdrant bundle.
struct BackupManagerView: View {
    @Bindable var viewModel: WorkspaceViewModel
    var onClose: () -> Void

    @State private var selection: BackupFile.ID?
    @State private var showNewBackup = false
    @State private var restoreRequest: RestoreRequest?
    @State private var confirmRestore = false
    @State private var isRestoring = false
    @State private var status: String?
    /// The backup that the Trash did not take, with the reason. It is removed
    /// for good only from the question that names it.
    @State private var refused: (file: BackupFile, reason: String)?
    @State private var progress = BackupProgress()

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
            if isRestoring || status != nil {
                Divider()
                HStack(spacing: 8) {
                    if isRestoring {
                        if let fraction = progress.fraction {
                            ProgressView(value: fraction).frame(width: 120)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Text(progress.label.map { L("Restoring \($0)…") } ?? L("Restoring…"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if let status {
                        // Room for a restore's two headline lines and its first
                        // failures; the tooltip has the rest.
                        Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(6).help(status)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { viewModel.refreshBackups() }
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
            L("Restore this backup? Existing objects may be overwritten."),
            isPresented: $confirmRestore, titleVisibility: .visible
        ) {
            Button(L("Restore"), role: .destructive) { if let file = selectedFile { restore(file, to: viewModel.dataSourceSession) } }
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

    private var toolbar: some View {
        HStack(spacing: 4) {
            toolButton(L("New Backup"), "plus", enabled: viewModel.session != nil || viewModel.dataSourceSession != nil) {
                showNewBackup = true
            }
            toolButton(L("Restore"), "arrow.up.doc", enabled: selectedFile != nil && !isRestoring) {
                if let file = selectedFile, viewModel.session != nil, !file.isBundle {
                    restoreRequest = RestoreRequest(file: file.url)
                } else {
                    confirmRestore = true
                }
            }
            .startsWrite()
            toolButton(L("Restore from File…"), "arrow.counterclockwise.circle", enabled: !isRestoring && (viewModel.session != nil || viewModel.dataSourceSession != nil)) {
                restoreRequest = RestoreRequest(file: nil)
            }
            .startsWrite()
            // Not under a restore, which reads the file, and whose progress
            // is where a failure of Delete would be shown. The list of work
            // is asked too: it still knows of the restore when this view was
            // made anew.
            let isRead = selectedFile.map { viewModel.runningWork.isRestoring($0.name) } ?? true
            toolButton(L("Move to Trash"), "trash", enabled: !isRestoring && !isRead) {
                if let file = selectedFile { delete(file, isConfirmed: false) }
            }
            toolButton(L("Show in Finder"), "folder", enabled: selectedFile != nil) {
                if let file = selectedFile { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
            }
            toolButton(L("Refresh"), "arrow.clockwise", enabled: true) { viewModel.refreshBackups() }
            Spacer()
            Button(L("Close"), action: onClose)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.bar)
    }

    private func toolButton(_ title: String, _ icon: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon) }
            .buttonStyle(.borderless)
            .focusEffectDisabled()
            .disabled(!enabled)
            .help(title)
            .accessibilityLabel(title)
    }

    // MARK: List

    @ViewBuilder
    private var content: some View {
        if viewModel.backupFiles.isEmpty {
            ContentUnavailableView(
                L("No backups yet"),
                systemImage: "externaldrive",
                description: Text(L("Create one with New Backup."))
            )
            .frame(maxHeight: .infinity)
        } else {
            List(selection: $selection) {
                ForEach(viewModel.backupFiles) { file in
                    HStack(spacing: 8) {
                        Image(systemName: file.isBundle ? "shippingbox" : "doc.text").accessibilityHidden(true)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.name).font(.callout)
                            Text(file.modified, format: .dateTime.day().month().year().hour().minute())
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(file.isBundle ? L("Bundle") : L("SQL"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .tag(file.id)
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.inset)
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
                directory: viewModel.backupDirectory,
                running: viewModel.runningWork,
                onCreated: { showNewBackup = false; viewModel.refreshBackups() },
                onCancel: { showNewBackup = false }
            )
        } else if let ds = viewModel.dataSourceSession {
            DataSourceBackupSheet(
                session: ds,
                collections: viewModel.collections.map(\.name),
                directory: viewModel.backupDirectory,
                running: viewModel.runningWork,
                onCreated: { showNewBackup = false; viewModel.refreshBackups() },
                onCancel: { showNewBackup = false }
            )
        } else {
            Text(L("No connection")).padding()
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

    // MARK: Restore

    func restore(_ file: BackupFile, to session: DataSourceSession?) {
        isRestoring = true
        status = nil
        progress.reset()
        let progress = progress
        let onProgress: @Sendable (Int, Int, String) -> Void = { done, total, label in
            Task { @MainActor in progress.update(done: done, total: total, label: label) }
        }
        viewModel.runningWork.start(.runningRestore(of: file.name, isUndone: false)) { _ in
            do {
                if let session, file.isBundle {
                    let result = try await DataSourceBackupService.restore(session: session, from: file.url, progress: onProgress)
                    status = DataSourceBackupService.summary(of: result)
                } else {
                    status = L("This backup doesn't match the current connection type.")
                }
                viewModel.refreshSchema(harvestReason: .ownDDL)
            } catch {
                status = error.localizedDescription
            }
            isRestoring = false
        }
    }
}
