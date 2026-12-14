import AppKit
import BerryCore
import Darwin
import SwiftUI

/// Offers the import of an earlier version's data folder once per install,
/// in the first workspace window that appears, and presents the same sheet
/// from File > "Import Data from an Earlier Version…".
///
/// A separate modifier keeps `WorkspaceView`'s modifier chain short enough
/// for the Swift 6.1 type checker.
struct LegacyDataImportPresenter: ViewModifier {
    @Binding var isPresented: Bool
    let viewModel: WorkspaceViewModel
    /// Whether the sheet was opened by the launch offer rather than from
    /// the menu.
    @State private var offeredAtLaunch = false

    /// The group container, looked up once: the entitlement check behind it
    /// would otherwise run on every render of the menu actions.
    @MainActor static let folder = LegacyDataImport.folder()
    @MainActor private static var offeredThisLaunch = false

    func body(content: Content) -> some View {
        content
            .task {
                guard let folder = Self.folder, !Self.offeredThisLaunch else { return }
                let state = LegacyDataImport.offerState(
                    in: folder, storeOpened: viewModel.store != nil, profileCount: viewModel.profiles.count
                )
                guard LegacyDataImport.offer(state) != .none else { return }
                Self.offeredThisLaunch = true
                LegacyDataImport.markOffered(in: folder)
                offeredAtLaunch = true
                isPresented = true
            }
            .sheet(isPresented: $isPresented, onDismiss: { offeredAtLaunch = false }) {
                if let folder = Self.folder {
                    LegacyDataImportSheet(folder: folder, offeredAtLaunch: offeredAtLaunch)
                }
            }
    }
}

struct LegacyDataImportSheet: View {
    let folder: URL
    let offeredAtLaunch: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var readyToQuit: Bool
    /// The sheet opened on a request an earlier launch saved but did not
    /// import.
    private let requestWaiting: Bool

    init(folder: URL, offeredAtLaunch: Bool) {
        self.folder = folder
        self.offeredAtLaunch = offeredAtLaunch
        requestWaiting = LegacyDataImport.requestPending(in: folder)
        _readyToQuit = State(initialValue: requestWaiting)
        _problem = State(initialValue: LegacyDataImport.lastImportFailed(in: folder)
            ? L("The last import did not complete. Choose the folder again.") : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Import Data from an Earlier Version"))
                .font(.headline)
            if readyToQuit && requestWaiting {
                Text(L("The import has not run yet. Quit every copy of BerryDB, then open BerryDB again."))
            } else if readyToQuit {
                Text(L("BerryDB quits to import the data. Open BerryDB again to finish."))
            } else {
                Text(L("If you used an earlier version of BerryDB on this Mac, its connections can be brought over. Choose its data folder to import them."))
                Text(L("Data already here is kept as a hidden backup. The chosen folder is not changed."))
                    .foregroundStyle(.secondary)
            }
            // Login keychain items carry an access list naming the code that
            // may read them
            // (https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains),
            // and the earlier versions were signed and ran outside the
            // sandbox. The import assumes this build cannot read their items
            // without a prompt per password, and does not try.
            Text(L("Saved passwords are not imported. Enter the password again for each connection after the import."))
                .foregroundStyle(.secondary)
            if let problem, !readyToQuit {
                Text(problem)
                    .foregroundStyle(.red)
            }
            HStack {
                if readyToQuit {
                    Spacer()
                    Button(L("Cancel")) {
                        LegacyDataImport.cancelRequest(in: folder)
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(L("Quit BerryDB")) { NSApp.terminate(nil) }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Spacer()
                    Button(offeredAtLaunch ? L("Close") : L("Cancel")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button(L("Choose Folder…")) { chooseFolder() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 4)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(width: 460)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = L("Choose the BerryDB data folder of an earlier version.")
        panel.directoryURL = Self.earlierDataFolder()
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // A folder chosen in an open panel stays reachable for the rest of
        // this run, enough to check it and to make the bookmark
        // (https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox).
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent(DataDirectoryMigration.storeFileName).path) else {
            problem = L("This folder has no store.sqlite file. Choose the BerryDB folder in Library/Application Support.")
            return
        }
        do {
            let bookmark = try url.bookmarkData(
                options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil
            )
            try LegacyDataImport.saveRequest(bookmark: bookmark, in: folder)
            problem = nil
            readyToQuit = true
        } catch {
            problem = L("The folder could not be kept for the import. Choose it again.")
        }
    }

    /// `Library/Application Support/BerryDB` in the user's real home
    /// folder, where the unsandboxed versions kept their data.
    /// In a sandboxed app `NSHomeDirectory()` is "the application's
    /// sandbox directory"
    /// (https://developer.apple.com/documentation/foundation/nshomedirectory()),
    /// so the home folder comes from the user database instead.
    static func earlierDataFolder() -> URL? {
        guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home), isDirectory: true)
            .appendingPathComponent("Library/Application Support/BerryDB", isDirectory: true)
    }
}
