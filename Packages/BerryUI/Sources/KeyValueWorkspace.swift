import BerryKeyValueKit
import Observation
import SwiftUI

/// Everything that is open of one key-value connection. The parts keep what
/// they hold while another one is in front.
@MainActor
@Observable
final class KeyValueWorkspace {
    enum Part: Hashable { case keys, console, server }

    var part = Part.keys
    let browser: KeyBrowserModel
    let console: KeyConsoleModel
    let server: KeyServerModel

    init(browser: KeyBrowserModel, channels: KeyChannelAccess) {
        self.browser = browser
        console = KeyConsoleModel(database: browser.database, access: channels)
        // Its figures are of the whole server, and every server has this one.
        server = KeyServerModel(database: 0, access: channels)
    }

    func openKey(_ key: KeyValueBytes) {
        part = .keys
        Task { await browser.open(key) }
    }

    func close() {
        browser.stopScan()
        console.close()
        server.close()
    }
}

struct KeyValueWorkspaceView: View {
    @Bindable var workspace: KeyValueWorkspace

    var body: some View {
        VStack(spacing: 0) {
            Picker(L("Tool"), selection: $workspace.part) {
                Text(L("Keys")).tag(KeyValueWorkspace.Part.keys)
                Text(L("Console")).tag(KeyValueWorkspace.Part.console)
                Text(L("Server")).tag(KeyValueWorkspace.Part.server)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .padding(BerryTheme.Space.sm)
            Divider()
            switch workspace.part {
            case .keys:
                KeyValueBrowserView(model: workspace.browser)
            case .console:
                KeyConsoleView(
                    model: workspace.console, listDatabase: workspace.browser.database,
                    onOpenKey: { workspace.openKey($0) }
                )
            case .server:
                KeyServerView(model: workspace.server) { workspace.openKey($0) }
            }
        }
    }
}
